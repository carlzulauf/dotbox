# Shared by git-worktree-start and git-worktree-stop, which are symlinked into
# ~/.local/bin and load this with require_relative (it follows the symlink).
#
# Runs on whichever ruby the calling shell has, often a project's own, so it
# sticks to the standard library and to what Ruby 3.1 understands.

require "digest"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "shellwords"
require "socket"
require "timeout"
require "yaml"

module GitWorktrees
  Error = Class.new(StandardError)

  # Progress goes to stderr, so stdout can be just the worktree's path.
  def self.say(message = "")
    warn message
  end

  # Git sets GIT_* for its subcommands and hooks, and callers leak their own
  # bundle or Rails env. Either would point our commands at the wrong place.
  CLEAN_ENV = %w[
    GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX GIT_COMMON_DIR
    BUNDLE_GEMFILE BUNDLE_BIN_PATH BUNDLER_SETUP BUNDLER_VERSION RUBYOPT
    RAILS_ENV RACK_ENV NODE_ENV DATABASE_URL PORT
  ].to_h { |name| [name, nil] }.merge("DIRENV_LOG_FORMAT" => "").freeze

  # git, scoped to one directory
  class Git
    Result = Struct.new(:out, :err, :ok) do
      alias_method :ok?, :ok
    end

    attr_reader :dir

    def initialize(dir)
      @dir = dir
    end

    def run(*args, stdin: "")
      out, err, status = Open3.capture3(CLEAN_ENV, "git", "-C", dir, *args, stdin_data: stdin)
      Result.new(out.chomp, err.strip, status.success?)
    end

    def ok?(*args) = run(*args).ok?

    # output, or nil if git failed or had nothing to say
    def read(*args)
      result = run(*args)
      result.out if result.ok? && !result.out.empty?
    end

    def run!(*args)
      result = run(*args)
      raise Error, "git #{args.join(' ')} failed:\n#{result.err}" unless result.ok?

      result.out
    end
  end

  # One entry of `git worktree list`
  Worktree = Struct.new(:path, :branch, :locked, :prunable, keyword_init: true)

  # A repository: its main checkout, its worktrees, and its branches
  class Repo
    FETCH_TIMEOUT = 60

    attr_reader :git

    def initialize(dir)
      raise Error, "#{dir} isn't a directory" unless File.directory?(dir)

      @start_dir = File.realpath(dir)
      here = Git.new(@start_dir)
      raise Error, "#{dir} isn't in a git repository" unless here.ok?("rev-parse", "--git-dir")
      raise Error, "bare repositories aren't supported" if here.read("rev-parse", "--is-bare-repository") == "true"

      @git = Git.new(here.run!("worktree", "list", "--porcelain")[/\Aworktree (.+)$/, 1])
    end

    def main = git.dir
    def name = File.basename(main)

    def worktrees
      git.run!("worktree", "list", "--porcelain").split("\n\n").map do |entry|
        Worktree.new(
          path: entry[/^worktree (.+)$/, 1],
          branch: entry[%r{^branch refs/heads/(.+)$}, 1],
          locked: entry.match?(/^locked/),
          prunable: entry.match?(/^prunable/)
        )
      end
    end

    def linked_worktrees = worktrees.drop(1)

    # the linked worktree the command was run from, if it was
    def current_worktree
      top = Git.new(@start_dir).read("rev-parse", "--show-toplevel")
      linked_worktrees.find { |worktree| worktree.path == top }
    end

    def remote
      @remote ||= begin
        remotes = git.run("remote").out.split("\n")
        remotes.include?("origin") ? "origin" : remotes.first
      end
    end

    def github? = git.read("remote", "get-url", remote.to_s).to_s.include?("github.com")

    def ref?(ref) = git.ok?("rev-parse", "--verify", "--quiet", "#{ref}^{commit}")
    def branch?(branch) = ref?("refs/heads/#{branch}")
    def remote_branch?(branch) = !remote.nil? && ref?("refs/remotes/#{remote}/#{branch}")

    # main, master, or whatever the remote calls it
    def primary_branch
      @primary_branch ||=
        git.read("symbolic-ref", "--short", "refs/remotes/#{remote}/HEAD")&.delete_prefix("#{remote}/") ||
        %w[main master trunk].find { |branch| remote_branch?(branch) || branch?(branch) } ||
        git.read("symbolic-ref", "--short", "HEAD") ||
        raise(Error, "can't tell which branch is primary; pass --from")
    end

    # where new branches start, and what counts as merged
    def primary_ref
      remote_branch?(primary_branch) ? "#{remote}/#{primary_branch}" : primary_branch
    end

    # false when there's a remote that couldn't be reached
    def fetch
      return true unless remote

      env = CLEAN_ENV.merge("GIT_TERMINAL_PROMPT" => "0")
      pid = Process.spawn(env, "git", "-C", main, "fetch", "--quiet", remote,
        in: File::NULL, out: File::NULL, err: File::NULL, pgroup: true)
      Timeout.timeout(FETCH_TIMEOUT) { Process.wait2(pid).last.success? }
    rescue Timeout::Error
      Process.kill("TERM", -pid)
      Process.wait(pid)
      false
    end

    # How the branch got into the primary branch, or nil if it didn't.
    # Squash and rebase merges leave no ancestry, so look at content too.
    def merged(branch, github: false)
      tip = "refs/heads/#{branch}"
      [primary_ref, primary_branch].uniq.select { |ref| ref?(ref) }.each do |target|
        return "merged into #{target}" if git.ok?("merge-base", "--is-ancestor", tip, target)
        return "its changes are in #{target}" if adds_nothing?(tip, target)
      end
      merged_pull_request(branch) if github && github?
    end

    # Runs the block while no other start or stop changes this repo
    def lock(&block)
      path = File.join(git.run!("rev-parse", "--path-format=absolute", "--git-common-dir"), "git-worktrees.lock")
      File.open(path, File::CREAT | File::RDWR) do |file|
        file.flock(File::LOCK_EX)
        block.call
      end
    end

    private

    def adds_nothing?(tip, target)
      merged = git.run("merge-tree", "--write-tree", target, tip)
      return true if merged.ok? && merged.out == git.read("rev-parse", "#{target}^{tree}")

      commits = git.read("cherry", target, tip).to_s.split("\n")
      commits.any? && commits.all? { |line| line.start_with?("-") }
    end

    # Only if the PR had every local commit; ones added since would be lost.
    def merged_pull_request(branch)
      out, _, status = Open3.capture3(CLEAN_ENV, "gh", "pr", "list", "--head", branch, "--state", "merged",
        "--json", "number,headRefOid", chdir: main)
      return unless status.success?

      tip = git.read("rev-parse", "refs/heads/#{branch}")
      pull = JSON.parse(out).find do |pr|
        pr["headRefOid"] == tip || git.ok?("merge-base", "--is-ancestor", tip, pr["headRefOid"])
      end
      "merged by PR ##{pull['number']}" if pull
    rescue Errno::ENOENT
      nil
    end
  end

  # Settings for one project: every matching entry of worktrees.yml, in order,
  # later ones winning. See the comments there for the format.
  class Config
    PATHS = ["~/.config/git/worktrees.yml", "~/.config/git/worktrees.%<host>s.yml"].freeze
    DEFAULTS = { "path" => "../worktrees/{project}/{branch}" }.freeze
    KEYS = %w[match path from copy link skip env databases needs hint setup teardown after_remove hooks].freeze

    attr_reader :repo, :settings

    def initialize(repo)
      @repo = repo
      @settings = entries.reduce(DEFAULTS) { |all, entry| merge(all, entry) }
    end

    def [](key) = settings[key]
    def list(key) = Array(settings[key])

    private

    def entries
      files.flat_map do |file|
        YAML.safe_load_file(file, aliases: true).to_h.filter_map do |name, entry|
          entry = entry.to_h
          unknown = entry.keys - KEYS
          raise Error, "#{file}: unknown setting in #{name}: #{unknown.join(', ')}" if unknown.any?

          entry if name == "defaults" || matches?(entry.fetch("match", name))
        end
      end
    rescue Psych::SyntaxError => e
      raise Error, "can't read the config: #{e.message}"
    end

    def files
      return [File.expand_path(ENV["GIT_WORKTREES_CONFIG"])] if ENV["GIT_WORKTREES_CONFIG"]

      PATHS.map { |path| File.expand_path(format(path, host: Socket.gethostname)) }.select { |path| File.exist?(path) }
    end

    # a project's name, a path or glob, or a /regex/ on the path
    def matches?(patterns)
      Array(patterns).any? do |pattern|
        case pattern
        when %r{\A/(.*)/\z} then repo.main.match?(Regexp.new($1))
        when %r{[/~]} then File.fnmatch?(File.expand_path(pattern), repo.main, File::FNM_PATHNAME)
        else File.fnmatch?(pattern, repo.name)
        end
      end
    end

    def merge(old, new)
      old.merge(new) { |_key, a, b| a.is_a?(Hash) && b.is_a?(Hash) ? merge(a, b) : b }
    end
  end

  # A linked worktree, with what start recorded about it. That's kept in the
  # worktree's own git dir, so it goes when the worktree does.
  class Checkout
    attr_reader :repo, :path, :branch, :git

    def initialize(repo, path, branch)
      @repo = repo
      @path = path
      @branch = branch
      @git = Git.new(path)
    end

    def git_dir = @git_dir ||= git.run!("rev-parse", "--absolute-git-dir")
    def state_file = File.join(git_dir, "git-worktrees.json")
    def log_file = File.join(git_dir, "git-worktrees.log")

    def state
      @state ||= File.exist?(state_file) ? JSON.parse(File.read(state_file)) : {}
    end

    def save(values)
      state.merge!(values)
      File.write(state_file, JSON.pretty_generate(state))
    end

    # Short, unique, and safe in a database name. Two worktrees can't share
    # one, as it ends in a hash of the path.
    def slug
      state["slug"] || begin
        words = branch.to_s.downcase.gsub(/[^a-z0-9]+/, "_").delete_prefix("_")[0, 20].delete_suffix("_")
        "#{words}_#{Digest::SHA256.hexdigest(path)[0, 6]}"
      end
    end

    # Starts from a hash of the path, so a recreated worktree tends to get the
    # same port back, and two are unlikely to want the same one.
    def port
      state["port"] || begin
        first = Digest::SHA256.hexdigest(path)[0, 8].to_i(16)
        taken = other_ports
        (0...10_000).lazy.map { |n| 20_000 + (first + n) % 10_000 }.find { |port| !taken.include?(port) && free?(port) }
      end
    end

    def expand(text)
      values = { "project" => repo.name, "branch" => branch, "slug" => slug, "port" => port,
                 "main" => repo.main, "worktree" => path }
      text.to_s.gsub(/\{(#{values.keys.join('|')})\}/) { values[$1].to_s }
    end

    # the command, run in a directory's dev environment: direnv's if it has
    # one, or else a flake's
    def in_dev_env(command, dir: path)
      return ["direnv", "exec", dir, "sh", "-c", command] if envrc?(dir)

      flake = [dir, repo.main].find { |place| File.exist?(File.join(place, "flake.nix")) }
      flake ? ["nix", "develop", flake, "--command", "sh", "-c", command] : ["sh", "-c", command]
    end

    # Whether it's the main checkout's flake this needs, as with a branch from
    # before there was one. Not its .envrc, which may load its .env too.
    def borrows_flake?
      !envrc?(path) && !File.exist?(File.join(path, "flake.nix")) && File.exist?(File.join(repo.main, "flake.nix"))
    end

    private

    def envrc?(dir)
      file = File.join(dir, ".envrc")
      File.exist?(file) && !File.read(file).strip.empty?
    end

    def other_ports
      common = git.run!("rev-parse", "--path-format=absolute", "--git-common-dir")
      files = Dir.glob(File.join(common, "worktrees/*/git-worktrees.json")) - [state_file]
      files.filter_map { |file| JSON.parse(File.read(file))["port"] }
    end

    def free?(port)
      TCPServer.new("127.0.0.1", port).close
      true
    rescue SystemCallError
      false
    end
  end

  # A command from `setup`, `teardown` or `after_remove`
  class Step
    attr_reader :command, :env, :hint, :label

    def self.all(list) = Array(list).map { |step| new(step) }

    def initialize(step)
      step = { "run" => step } unless step.is_a?(Hash)
      @command = step.fetch("run")
      @label = step["label"] || @command.lines.first.strip
      @needs = Array(step["needs"])
      @hint = step["hint"]
      @env = step["env"].to_h.transform_values(&:to_s)
    end

    # services the step needs that aren't up, as host:port
    def missing
      addresses = @needs.map { |need| need.to_s.include?(":") ? need.to_s : "127.0.0.1:#{need}" }
      addresses.reject { |address| up?(*address.split(":")) }
    end

    private

    def up?(host, port)
      Socket.tcp(host, port.to_i, connect_timeout: 1, &:close)
      true
    rescue SystemCallError, SocketError
      false
    end
  end

  # Runs steps with their output in a log, which is only shown if one fails
  class StepRunner
    attr_reader :checkout, :dir, :log, :verbose

    def initialize(checkout, dir: checkout.path, log: checkout.log_file, verbose: false)
      @checkout = checkout
      @dir = dir
      @log = log
      @verbose = verbose
    end

    # :ok, :failed, or :skipped if a service it needs is down
    def call(step)
      command = checkout.expand(step.command)
      label = step.label
      label = "#{label[0, 97]}..." if label.size > 100

      if (missing = step.missing).any?
        GitWorktrees.say "  skip  #{label} (nothing is listening on #{missing.join(', ')})"
        GitWorktrees.say "        #{checkout.expand(step.hint)}" if step.hint
        return :skipped
      end

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      ok, output = run(command, step.env)
      seconds = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(1)
      GitWorktrees.say "  #{ok ? 'ok  ' : 'FAIL'}  #{label} (#{seconds}s)"
      return :ok if ok

      GitWorktrees.say output.lines.last(25).map { |line| "        #{line}" }.join unless verbose
      :failed
    end

    private

    def run(command, env)
      output = +""
      full_env = CLEAN_ENV.merge(env.transform_values { |value| checkout.expand(value) })
      Open3.popen2e(full_env, *checkout.in_dev_env(command, dir: dir), chdir: dir) do |stdin, out, process|
        stdin.close
        File.open(log, "a") do |file|
          file.puts "$ #{command}"
          out.each_line do |line|
            output << line.scrub
            file.write line
            file.flush
            GitWorktrees.say line if verbose
          end
        end
        return [process.value.success?, output]
      end
    end
  end

  # KEY=value lines in a dotenv file
  class EnvFile
    def initialize(path)
      @path = path
    end

    def set(key, value)
      # a linked file is the main checkout's: give this worktree its own
      if File.symlink?(@path)
        contents = File.read(@path)
        File.delete(@path)
        File.write(@path, contents, perm: 0o600)
      end

      text = File.exist?(@path) ? File.read(@path) : ""
      line = "#{key}=#{value}"
      pattern = /^(export[ \t]+)?#{Regexp.escape(key)}[ \t]*=.*$/
      if text.match?(pattern)
        text = text.gsub(pattern) { "#{$1}#{line}" }
      else
        text += "\n" unless text.empty? || text.end_with?("\n")
        text += "#{line}\n"
      end
      FileUtils.mkdir_p(File.dirname(@path))
      File.write(@path, text)
    end

    def port? = File.exist?(@path) && File.read(@path).match?(/^(export[ \t]+)?PORT[ \t]*=[ \t]*["']?\d+/)
  end
end
