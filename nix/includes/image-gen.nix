# Local image generation: ComfyUI (web UI and API on port 8188) and
# stable-diffusion.cpp (sd-cli, sd-server), sharing one copy of each model.
#
# Pick a machine's models with dotbox.imageGen.models. Each one shows up in
# ComfyUI's model folders, and as an sd-<model> command that is sd-cli with the
# model's files and recommended settings filled in:
#
#   sd-klein -p "a lighthouse in a storm" -W 1024 -H 1024 -o lighthouse.png
#
# The weights are pinned by hash and live in the Nix store, so dropping a model
# from the list frees its space at the next garbage collection.
{ config, lib, pkgs, pkgs-unstable, ... }:
let
  cfg = config.dotbox.imageGen;

  # Comfy-Org's repackaged weights, which both programs load as they are
  hf = repo: rev: folder: path: hash: {
    name = baseNameOf path;
    url = "https://huggingface.co/Comfy-Org/${repo}/resolve/${rev}/${path}";
    inherit hash;
    installPaths = [ folder ];
  };
  klein = hf "flux2-klein-4B" "5b3abca5c0dc1ecd4eaf3340868d09063fc1c965";
  zImage = hf "z_image_turbo" "6fc90a3b1b653e935a0d175e260736de25b84df5";
  qwen = hf "Qwen-Image-2.1" "aacf31a6d48e707f352ecba714cee0680da3479b";
  mage = hf "Mage-Flow" "6ff68fbf3c667325e961d551691b246791d5eec0";

  # FLUX.2 klein 4B and Z-Image share this text encoder
  qwen3-4b = klein "text_encoders" "split_files/text_encoders/qwen_3_4b.safetensors"
    "sha256-bGcUmFc6wvelUBUCzM6NKwjqbKL2YcRY5wjzazbt/Fo=";

  catalog = {
    # FLUX.2 klein 4B: Apache-2.0, 16GB. Quick, and light enough for phx
    klein = {
      diffusion = klein "diffusion_models" "split_files/diffusion_models/flux-2-klein-4b.safetensors"
        "sha256-7D1Oczp3H2HAUvtIVsSLM2xV6vLGVIfCofrrm72no0M=";
      encoder = qwen3-4b;
      vae = klein "vae" "split_files/vae/flux2-vae.safetensors"
        "sha256-ho/ns0PMjzoZ28/K+8PV+IiAK+P4m9gbZbNiGgZs6PM=";
      args = [ "--steps" "4" "--cfg-scale" "1" ];
    };
    # Z-Image Turbo: Apache-2.0, 21GB (8GB of it shared with klein)
    z-image = {
      diffusion = zImage "diffusion_models" "split_files/diffusion_models/z_image_turbo_bf16.safetensors"
        "sha256-JAdhMFC4Cf/f8YpKyZr4Pqa5VEPs69+A4GSnnIJVdKY=";
      encoder = qwen3-4b;
      vae = zImage "vae" "split_files/vae/ae.safetensors"
        "sha256-r8jignLNFds5GbrNtpGM6cHtIulssSxNXtD7qCNSnjg=";
      args = [ "--steps" "8" "--cfg-scale" "1" ];
    };
    # Qwen Image 2.1 Turbo: 17GB. Qwen Research License, so check its terms
    # before any commercial use
    qwen = {
      diffusion = qwen "diffusion_models" "diffusion_models/qwen_image_2.1_turbo_int8_convrot.safetensors"
        "sha256-gUSgGClkqoQDrW28AR24NzBBZ9I1Fhuaq6qFMulnMUw=";
      encoder = qwen "text_encoders" "text_encoders/qwen3vl_8b_int8_convrot.safetensors"
        "sha256-i/0PbhKr8tLWl+zIiOXpCw1nQdZwjwV5n1OvpWBFLo8=";
      vae = qwen "vae" "vae/qwen_image_2.1_vae_bf16.safetensors"
        "sha256-uyH3RzBR4aw2hRXdPy4VzUTXoRdI7ogj4d3KPkh2t8k=";
      args = [ "--steps" "8" "--cfg-scale" "1" "--sampling-method" "euler" "--sigmas" "qwen-image-2.1-turbo" ];
    };
    # Mage-Flow Turbo: MIT, 13GB. The fastest of these on Strix Halo
    mage = {
      diffusion = mage "diffusion_models" "diffusion_models/mage_flow_turbo_int8_convrot.safetensors"
        "sha256-Mnw5Z6UZDqUuRT7D3YG6Fo43oqD/LHY6o+kmC7vhkTw=";
      encoder = mage "text_encoders" "text_encoders/qwen3vl_4b_bf16.safetensors"
        "sha256-NvP/RH71kgFyLo+c5gIMmBn9z7pqomCMTgmxwM4RTjQ=";
      vae = mage "vae" "vae/mage_flow_vae_bf16.safetensors"
        "sha256-NOB23B6KFTIeHge+URHVnPFt0QuAS3x+ILTeKQE0J+A=";
      args = [ "--steps" "4" "--cfg-scale" "1" ];
    };
  };
  enabled = lib.getAttrs cfg.models catalog;

  # The same derivation services.comfyui makes of a model, so it's stored once
  fetch = file: pkgs.fetchurl { inherit (file) name url hash; };

  sdCommand = name: model: pkgs.writeShellScriptBin "sd-${name}" ''
    exec ${lib.getExe' (cfg.sdPackageFor.${name} or cfg.sdPackage) "sd-cli"} \
      --diffusion-model ${fetch model.diffusion} \
      --llm ${fetch model.encoder} \
      --vae ${fetch model.vae} \
      ${lib.escapeShellArgs model.args} "$@"
  '';
in
{
  options.dotbox.imageGen = {
    models = lib.mkOption {
      type = lib.types.listOf (lib.types.enum (lib.attrNames catalog));
      default = [ "klein" ];
      description = "Image models to install for ComfyUI and stable-diffusion.cpp.";
    };
    sdPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.stable-diffusion-cpp-vulkan;
      description = "The stable-diffusion.cpp build to use.";
    };
    sdPackageFor = lib.mkOption {
      type = lib.types.attrsOf lib.types.package;
      default = { };
      description = "Builds to use instead of sdPackage for particular models' sd-<model> commands.";
    };
  };

  config = {
    # Plain comfyui has no AMD GPU support. The ROCm one is only in
    # cache.nixos.org whole from nixos-unstable (as of 2026-12-30); the stable
    # release's builds parts of it locally.
    #
    # Local only by default. ComfyUI has no authentication.
    services.comfyui = {
      enable = true;
      package = pkgs-unstable.pkgsRocm.comfyui;
      models = lib.unique (lib.concatMap (m: [ m.diffusion m.encoder m.vae ]) (lib.attrValues enabled));
    };

    # torch always loads rocprofiler-sdk, which uses up the process's KFD events
    # and leaves a ROCm thread polling at 100% CPU while idle. Turning it off only
    # costs GPU profiling. Drop once nixpkgs' ROCm has the fix:
    # https://github.com/ROCm/rocm-systems/pull/13179
    systemd.services.comfyui.environment.ROCPROFILER_REGISTER_ENABLED = "0";

    environment.systemPackages = [ cfg.sdPackage ] ++ lib.mapAttrsToList sdCommand enabled;
  };
}
