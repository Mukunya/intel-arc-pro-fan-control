{ config, lib, pkgs, ... }:

let
  cfg = config.services.intel-arc-pro-fan-control;
  package = cfg.package;
  kernelPackage = config.boot.kernelPackages.kernel;
  xeModule = pkgs.callPackage ./xe-module.nix {
    kernel = kernelPackage;
    kernelModuleMakeFlags = config.boot.kernelPackages.kernelModuleMakeFlags;
  };
  xeConfig = lib.splitString "\n" (builtins.readFile kernelPackage.configfile);
  inherit (lib) mkEnableOption mkIf mkOption types;

  retryScript = command: pkgs.writeShellScript "xe-gpu-service-start" ''
    for attempt in {1..15}; do
      ${command} boot && exit 0
      ${pkgs.coreutils}/bin/sleep 2
    done
    exit 1
  '';
in
{
  options.services.intel-arc-pro-fan-control = {
    enable = mkEnableOption "Intel Arc Pro userland tools";

    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ./package.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage ./nix/package.nix { }";
      description = "The Intel Arc Pro fan-control and GPU-tuning package to install.";
    };

    fanCurve = {
      enable = mkEnableOption "applying a saved fan curve at boot";
      config = mkOption {
        type = types.str;
        default = builtins.readFile ../systemd/etc/xe-fan-curve.conf;
        description = "Contents of /etc/xe-fan-curve.conf.";
      };
    };

    gpuTuning = {
      enable = mkEnableOption "applying saved power, PCODE, and clock settings at boot";
      config = mkOption {
        type = types.str;
        default = builtins.readFile ../systemd/etc/xe-gpu-tune.conf;
        description = "Contents of /etc/xe-gpu-tune.conf.";
      };
    };

    kernel.enable = mkEnableOption "building and loading a patched xe kernel module";
    overclock.enable = mkEnableOption "re-applying saved GPU overclock settings at boot";
    vramUsage.enable = mkEnableOption "the root-only VRAM usage exporter for the GUI";
  };

  config = mkIf cfg.enable (lib.mkMerge [
    {
      assertions = [
        {
          assertion = !cfg.kernel.enable || builtins.elem "CONFIG_DRM_XE=m" xeConfig;
          message = ''
            services.intel-arc-pro-fan-control.kernel.enable requires the selected
            kernel to build xe as a module (CONFIG_DRM_XE=m). Choose a compatible
            boot.kernelPackages kernel configuration; CONFIG_DRM_XE=y cannot be
            replaced with an extra module.
          '';
        }
        {
          assertion = !(cfg.fanCurve.enable || cfg.overclock.enable) || cfg.kernel.enable;
          message = ''
            Fan-curve and overclock persistence require
            services.intel-arc-pro-fan-control.kernel.enable = true so the
            patched xe module is built and installed.
          '';
        }
      ];
    }

    {
      environment.systemPackages = [ package ];
      environment.etc."xe-fan-curve.conf".text = cfg.fanCurve.config;
      environment.etc."xe-gpu-tune.conf".text = cfg.gpuTuning.config;
    }

    (mkIf cfg.kernel.enable {
      boot.extraModulePackages = [ xeModule ];
      boot.kernelModules = [ "xe" ];
    })

    (mkIf cfg.fanCurve.enable {
      systemd.services.xe-fan-curve = {
        description = "Apply custom Intel Arc GPU fan curve";
        wantedBy = [ "multi-user.target" ];
        after = [ "systemd-udev-settle.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = retryScript "${package}/bin/xe-fan-curve";
          ExecStop = "${package}/bin/xe-fan-curve auto";
        };
      };
    })

    (mkIf cfg.gpuTuning.enable {
      systemd.services.xe-gpu-tune = {
        description = "Apply Intel Arc GPU power and clock settings";
        wantedBy = [ "multi-user.target" ];
        after = [ "systemd-udev-settle.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = retryScript "${package}/bin/xe-gpu-tune";
          ExecStop = "${package}/bin/xe-gpu-tune reset";
        };
      };
    })

    (mkIf cfg.overclock.enable {
      environment.sessionVariables.XE_GPU_OC_CONFIG = "/var/lib/xe-gpu-oc/xe-gpu-oc.conf";
      systemd.services.xe-gpu-oc = {
        description = "Re-apply Intel Arc GPU overclock settings";
        wantedBy = [ "multi-user.target" ];
        after = [ "systemd-udev-settle.service" "xe-gpu-tune.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          StateDirectory = "xe-gpu-oc";
          Environment = "XE_GPU_OC_CONFIG=/var/lib/xe-gpu-oc/xe-gpu-oc.conf";
          ExecStart = retryScript "${package}/bin/xe-gpu-oc";
          ExecStop = "${package}/bin/xe-gpu-oc reset";
        };
      };
    })

    (mkIf cfg.vramUsage.enable {
      systemd.services.xe-gpu-vram = {
        description = "Export Intel Arc GPU VRAM usage for the dashboard";
        wantedBy = [ "multi-user.target" ];
        after = [ "systemd-udev-settle.service" ];
        path = [ pkgs.coreutils pkgs.gnused ];
        serviceConfig = {
          ExecStart = "${package}/bin/xe-gpu-vramd";
          Restart = "always";
          RestartSec = 5;
        };
      };
    })
  ]);
}
