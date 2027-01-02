#!/usr/bin/env ruby

# Tests git-worktree-start and git-worktree-stop on throwaway repositories.
# Needs only git and ruby: ruby test/git_worktrees_test.rb

require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "tmpdir"

class GitWorktreesTest < Minitest::Test
  BIN = File.expand_path("../home/.local/bin", __dir__)

  def setup
    @tmp = File.realpath(Dir.mktmpdir("git-worktrees"))
    @env = {
      "HOME" => @tmp, "XDG_DATA_HOME" => "#{@tmp}/data", "GIT_CONFIG_GLOBAL" => "#{@tmp}/gitconfig",
      "GIT_WORKTREES_CONFIG" => "#{@tmp}/worktrees.yml"
    }
    File.write("#{@tmp}/gitconfig", "[user]\nname = T\nemail = t@example.com\n[init]\ndefaultBranch = main\n")
    configure("")

    @main = "#{@tmp}/app"
    git("init", "--quiet", "--bare", "#{@tmp}/origin.git", dir: @tmp)
    git("clone", "--quiet", "#{@tmp}/origin.git", @main, dir: @tmp)
    write(".gitignore", ".env\n.env.*\n/config/*.key\n/config/local.yml\n/log\n")
    commit("README", "hello")
    git("push", "--quiet", "origin", "main")
    git("remote", "set-head", "origin", "main")
  end

  def teardown = FileUtils.rm_rf(@tmp)

  # -- start

  def test_new_branch_goes_next_to_the_project_and_only_the_path_is_on_stdout
    out, = start("feature/one")
    assert_equal "#{@tmp}/worktrees/app/feature/one\n", out
    assert_equal "feature/one", git("branch", "--show-current", dir: out.chomp)
    refute git?("rev-parse", "feature/one@{upstream}"), "a new branch shouldn't track main"
  end

  def test_from_inside_a_worktree_it_still_goes_next_to_the_main_checkout
    first = start("one").first.chomp
    assert_equal "#{@tmp}/worktrees/app/two\n", start("two", "-C", first).first
  end

  def test_uses_a_branch_that_is_only_on_the_remote
    push_from_elsewhere("theirs")
    path = start("theirs").first.chomp
    assert_path_exists "#{path}/theirs.txt"
    assert_equal "origin/theirs", git("rev-parse", "--abbrev-ref", "theirs@{upstream}")
  end

  def test_new_branches_start_from_the_remotes_latest_primary
    push_from_elsewhere("main")
    assert_path_exists "#{start('one').first.chomp}/main.txt"
  end

  def test_running_it_again_finds_the_same_worktree
    assert_equal start("one").first, start("one").first
  end

  def test_refuses_the_branch_the_main_checkout_is_on
    assert_match(/checked out in the main checkout/, start("main", ok: false).last)
  end

  def test_refuses_a_directory_that_is_something_else
    FileUtils.mkdir_p("#{@tmp}/worktrees/app/one")
    File.write("#{@tmp}/worktrees/app/one/file", "")
    assert_match(/already exists/, start("one", ok: false).last)
    refute git?("rev-parse", "--verify", "one")
  end

  def test_works_offline
    git("remote", "set-url", "origin", "#{@tmp}/gone.git")
    assert_match(/couldn't fetch/, start("one").last)
  end

  def test_copies_ignored_config_but_nothing_that_could_be_committed
    write("config/a.key", "secret")
    write("config/local.yml", "x")
    write("config/notes.txt", "untracked, and not ignored")
    write("log/dev.log", "x")
    path = start("one").first.chomp
    assert_path_exists "#{path}/config/a.key"
    assert_path_exists "#{path}/config/local.yml"
    refute_path_exists "#{path}/config/notes.txt"
    refute_path_exists "#{path}/log"
    assert_empty git("status", "--porcelain", dir: path)
  end

  def test_copied_ports_change_and_the_main_checkouts_does_not
    write(".env", "PORT=3000\nMYSQL_PORT=3306\n")
    path = start("one").first.chomp
    port = state(path)["port"]
    assert_equal "PORT=#{port}\nMYSQL_PORT=3306\n", File.read("#{path}/.env")
    assert_equal "PORT=3000\nMYSQL_PORT=3306\n", File.read("#{@main}/.env")
    refute_equal port, state(start("two").first.chomp)["port"]
  end

  def test_writing_to_a_linked_env_file_leaves_the_main_checkouts_alone
    write(".env.local", "NAME=shared\n")
    configure("app: {link: [.env.local], env: {.env.local: {NAME: 'own_{slug}'}}}")
    path = start("one").first.chomp
    assert_equal "NAME=shared\n", File.read("#{@main}/.env.local")
    assert_equal "NAME=own_#{state(path)['slug']}\n", File.read("#{path}/.env.local")
  end

  def test_honors_wt_sync_manifests
    write("config/a.key", "secret")
    File.write("#{@main}/.git/wt-sync.conf", "# comment\nlink config/*.key\n")
    assert File.symlink?("#{start('one').first.chomp}/config/a.key")
  end

  def test_a_failed_setup_still_gives_the_path_and_resumes
    configure("app: {setup: ['test -e {main}/ready', 'echo ran >> ran']}")
    out, err = start("one", ok: false)
    path = out.chomp
    assert_match(/FAIL/, err)
    refute_path_exists "#{path}/ran"

    write("ready", "")
    2.times { start("one") }
    assert_equal "ran\n", File.read("#{path}/ran"), "should run once it can, and then not again"
  end

  def test_steps_wait_for_services_that_are_down
    configure("app: {setup: [{run: 'touch ran', needs: 1, hint: start the thing}]}")
    out, err = start("one")
    assert_match(/start the thing/, err)
    assert_equal "incomplete", state(out.chomp)["setup"]
  end

  def test_does_not_set_up_a_branch_that_changes_envrc
    configure("app: {setup: ['touch ran']}")
    git("switch", "--quiet", "-c", "sneaky")
    commit(".envrc", "echo hi")
    git("switch", "--quiet", "main")
    out, err = start("sneaky", ok: false)
    assert_match(/changes .envrc/, err)
    refute_path_exists "#{out.chomp}/ran"
  end

  def test_config_matches_by_name_path_and_regex
    configure(<<~YAML)
      defaults: {path: "../elsewhere/{project}/{branch}"}
      by-path: {match: "#{@tmp}/a*", env: {.env: {A: 1}}}
      by-regex: {match: "/app$/", env: {.env: {B: 2}}}
      other: {env: {.env: {C: 3}}}
    YAML
    path = start("one").first.chomp
    assert_equal "#{@tmp}/elsewhere/app/one", path
    assert_equal "A=1\nB=2\n", File.read("#{path}/.env")
  end

  def test_rejects_misspelled_settings
    configure("app: {coppy: [x]}")
    assert_match(/unknown setting in app: coppy/, start("one", ok: false).last)
  end

  def test_simultaneous_starts_share_one_worktree_and_one_setup
    configure("app: {setup: ['sleep 1; echo ran >> ran']}")
    paths = Array.new(3) { Thread.new { start("one").first } }.map(&:value)
    assert_equal 1, paths.uniq.size
    assert_equal "ran\n", File.read("#{paths.first.chomp}/ran")
  end

  def test_a_branch_from_before_the_flake_is_told_to_use_the_main_checkouts
    commit("flake.nix", "{}")
    assert_match(/nix develop #{@main}/, start("one").last)
  end

  # -- stop

  def test_removes_the_worktree_its_empty_parents_and_a_merged_branch
    path = start("feature/one").first.chomp
    stop("feature/one")
    refute_path_exists path
    refute_path_exists "#{@tmp}/worktrees/app"
    refute git?("rev-parse", "--verify", "feature/one")
  end

  def test_stops_the_worktree_it_is_run_from
    path = start("one").first.chomp
    _, status = Open3.capture2e(@env, "#{BIN}/git-worktree-stop", chdir: path)
    assert status.success?
    refute_path_exists path
  end

  def test_refuses_to_discard_uncommitted_changes
    path = start("one").first.chomp
    File.write("#{path}/new.txt", "work")
    assert_match(/new\.txt/, stop("one", ok: false).last)
    assert_path_exists "#{path}/new.txt"
    stop("one", "--force")
    refute_path_exists path
  end

  def test_keeps_an_unmerged_branch
    path = start("one").first.chomp
    commit("work.txt", "work", dir: path)
    assert_match(/only here/, stop("one").last)
    refute_path_exists path
    assert git?("rev-parse", "--verify", "one")
  end

  def test_finds_a_squash_merge_on_the_remote
    path = start("one").first.chomp
    commit("a.txt", "a", dir: path)
    commit("b.txt", "b", dir: path)
    git("push", "--quiet", "origin", "one", dir: path)
    elsewhere do |clone|
      git("merge", "--quiet", "--squash", "origin/one", dir: clone)
      git("commit", "--quiet", "-m", "squashed", dir: clone)
      git("push", "--quiet", "origin", "main", dir: clone)
    end
    assert_match(/Deleted the branch one/, stop("one").last)
  end

  def test_finds_a_rebase_merge_even_after_the_lines_change_again
    path = start("one").first.chomp
    commit("a.txt", "a", dir: path)
    git("push", "--quiet", "origin", "one", dir: path)
    elsewhere do |clone|
      commit("other.txt", "x", dir: clone)
      git("cherry-pick", "origin/one", dir: clone)
      commit("a.txt", "changed since", dir: clone)
      git("push", "--quiet", "origin", "main", dir: clone)
    end
    assert_match(/Deleted the branch one/, stop("one").last)
  end

  def test_keeps_a_branch_with_work_added_after_it_merged
    path = start("one").first.chomp
    commit("a.txt", "a", dir: path)
    git("push", "--quiet", "origin", "one:main", dir: path)
    commit("b.txt", "b", dir: path)
    assert_match(/Kept the branch one/, stop("one").last)
  end

  def test_refuses_to_drop_detached_commits
    path = "#{@tmp}/detached"
    git("worktree", "add", "--quiet", "--detach", path)
    commit("a.txt", "a", dir: path)
    assert_match(/on no branch/, stop(path, ok: false).last)
  end

  def test_never_removes_the_main_checkout
    assert_match(/main checkout/, stop("main", ok: false).last)
    assert_match(/not in a linked worktree/, stop(ok: false).last)
  end

  def test_failed_teardown_keeps_the_worktree
    configure("app: {teardown: ['false']}")
    path = start("one").first.chomp
    assert_match(/teardown didn't finish/, stop("one", ok: false).last)
    assert_path_exists path
    stop("one", "--force")
    refute_path_exists path
  end

  def test_cleans_up_after_a_directory_that_was_deleted_by_hand
    FileUtils.rm_rf(start("one").first.chomp)
    stop("one")
    refute git?("rev-parse", "--verify", "one")
  end

  private

  def start(*args, ok: true) = run_script("git-worktree-start", args, ok)
  def stop(*args, ok: true) = run_script("git-worktree-stop", args, ok)

  def run_script(name, args, ok)
    out, err, status = Open3.capture3(@env, "#{BIN}/#{name}", *args, chdir: @main)
    assert_equal ok, status.success?, err
    [out, err]
  end

  def git(*args, dir: @main)
    out, status = Open3.capture2e(@env, "git", "-C", dir, *args)
    assert status.success?, "git #{args.join(' ')}: #{out}"
    out.chomp
  end

  def git?(*args) = Open3.capture2e(@env, "git", "-C", @main, *args).last.success?
  def configure(yaml) = File.write("#{@tmp}/worktrees.yml", yaml)
  def state(path) = JSON.parse(File.read("#{git('rev-parse', '--absolute-git-dir', dir: path)}/git-worktrees.json"))

  def write(file, text, dir: @main)
    FileUtils.mkdir_p(File.dirname("#{dir}/#{file}"))
    File.write("#{dir}/#{file}", text)
  end

  def commit(file, text, dir: @main)
    write(file, text, dir: dir)
    git("add", "--all", dir: dir)
    git("commit", "--quiet", "-m", "Change #{file}", dir: dir)
  end

  def elsewhere
    clone = Dir.mktmpdir("clone", @tmp)
    git("clone", "--quiet", "#{@tmp}/origin.git", clone, dir: @tmp)
    yield clone
  end

  def push_from_elsewhere(branch)
    elsewhere do |clone|
      git("switch", "--quiet", "-C", branch, dir: clone)
      commit("#{branch}.txt", branch, dir: clone)
      git("push", "--quiet", "origin", branch, dir: clone)
    end
  end
end
