{
  pkgs,
  system,
  self,
  nixpkgs,
}: let
  inherit (pkgs) lib;
  harborLib = self.lib;

  render = let
    dxvk = harborLib.mkDxvkConf pkgs {
      "d3d9.maxFrameLatency" = 1;
      "dxvk.tearFree" = true;
    };
    basalt = harborLib.mkVkBasaltConf pkgs {
      effects = "cas";
      casSharpness = 0.35;
    };
  in
    pkgs.runCommand "harbor-game-render" {} ''
      diff ${dxvk} ${pkgs.writeText "dxvk.golden" ''
        d3d9.maxFrameLatency = 1
        dxvk.tearFree = True
      ''}
      diff ${basalt} ${pkgs.writeText "vkBasalt.golden" ''
        casSharpness = 0.35
        effects = cas
      ''}
      touch $out
    '';

  # Eval only: the toplevel and steam derivations are instantiated, never built.
  mkSystem = {
    amc ? null,
    observe ? {},
  }:
    nixpkgs.lib.nixosSystem {
      modules = [
        self.nixosModules.default
        {
          nixpkgs.hostPlatform = system;
          nixpkgs.config.allowUnfree = true;
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "none";
            fsType = "tmpfs";
          };
          system.stateVersion = "26.05";
          harbor-game = {
            steam = {
              enable = true;
              extraArgs = "-cef-disable-gpu";
              extraEnv.LIBVA_DRIVER_NAME = "dummy";
              amc.package = amc;
              inherit observe;
            };
            ntsync.enable = true;
          };
        }
      ];
    };
  withAmc = mkSystem {amc = pkgs.hello;};
  withoutAmc = mkSystem {};
  observeOnly = mkSystem {
    observe = {
      enable = true;
      coldClientStartCommand = "echo cold-start";
      coldClientReadyCommand = "echo cold-ready";
      launchIntentCommand = "echo launch-intent";
      gameExitCommand = "echo game-exit";
    };
  };
  withAmcAndObserve = mkSystem {
    amc = pkgs.hello;
    observe = {
      enable = true;
      coldClientStartCommand = "echo cold-start";
      coldClientReadyCommand = "echo cold-ready";
      launchIntentCommand = "echo launch-intent";
      gameExitCommand = "echo game-exit";
    };
  };
  names = c: map lib.getName c.config.programs.steam.extraPackages;
  gamemoderunText = c: (builtins.head c.config.programs.steam.extraPackages).text;

  moduleEval =
    assert lib.assertMsg (builtins.elem "hello" (names withAmc) && !builtins.elem "hello" (names withoutAmc)) "amc package missing from steam extraPackages";
    assert lib.assertMsg (!builtins.elem "hello" (names observeOnly)) "observe-only mode must not require amc package";
    assert lib.assertMsg (withAmc.config.programs.steam.package.drvPath != withoutAmc.config.programs.steam.package.drvPath) "amc wrapper not applied to steam";
    assert lib.assertMsg (lib.hasInfix "steam-amc-payload" (withAmc.config.programs.steam.package.buildCommand or "")) "amc wrapper must run inside steam buildCommand (postFixup is skipped by buildFHSEnv)";
    assert lib.assertMsg (observeOnly.config.programs.steam.package.drvPath != withoutAmc.config.programs.steam.package.drvPath) "cold-steam observe wrapper not applied independently of amc";
    assert lib.assertMsg (lib.hasInfix "steam-harbor-payload" (observeOnly.config.programs.steam.package.buildCommand or "")) "cold-steam observe wrapper must run inside steam buildCommand (postFixup is skipped by buildFHSEnv)";
    assert lib.assertMsg (withAmcAndObserve.config.programs.steam.package.drvPath != withAmc.config.programs.steam.package.drvPath) "cold-steam observe wrapper must compose with amc";
    assert lib.assertMsg (lib.hasInfix "steam-harbor-payload" (withAmcAndObserve.config.programs.steam.package.buildCommand or "")) "composed cold-steam observe wrapper must run inside steam buildCommand";
    assert lib.assertMsg (lib.hasInfix "echo launch-intent" (gamemoderunText observeOnly) && lib.hasInfix "echo game-exit" (gamemoderunText observeOnly) && !lib.hasInfix "amc prepare" (gamemoderunText observeOnly)) "gamemoderun observe hooks must work without amc";
    assert lib.assertMsg (lib.hasInfix "echo launch-intent" (gamemoderunText withAmcAndObserve) && lib.hasInfix "echo game-exit" (gamemoderunText withAmcAndObserve) && lib.hasInfix "prepare --profile" (gamemoderunText withAmcAndObserve)) "gamemoderun observe hooks must compose with amc";
    assert lib.assertMsg (!lib.hasInfix "launch-intent" (gamemoderunText withoutAmc)) "observe hooks must stay inert when disabled";
    assert lib.assertMsg (builtins.elem "ntsync" withAmc.config.boot.kernelModules) "ntsync module not loaded";
    assert lib.assertMsg withAmc.config.programs.gamemode.enable "gamemode not enabled";
    assert lib.assertMsg (withAmc.config.systemd.user.services."app-steam@autostart".serviceConfig.OOMPolicy == "kill") "steam OOMPolicy drop-in missing";
    # Discard the string context so evaluating the toplevel never builds it.
      pkgs.writeText "harbor-game-module-eval" (builtins.unsafeDiscardStringContext "${withAmc.config.system.build.toplevel.drvPath}\n${withoutAmc.config.system.build.toplevel.drvPath}\n${observeOnly.config.system.build.toplevel.drvPath}\n${withAmcAndObserve.config.system.build.toplevel.drvPath}\n");
in {
  inherit render;
  module-eval = moduleEval;
}
