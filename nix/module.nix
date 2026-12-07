{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.harbor-game;
  amc = cfg.steam.amc.package;
  prepared = amc != null;
  obs = cfg.steam.observe;
  observeEnabled = obs.enable;
  observeColdSteam =
    observeEnabled
    && (obs.coldClientStartCommand != null || obs.coldClientReadyCommand != null);
  observeLaunchIntent = observeEnabled && obs.launchIntentCommand != null;
  observeGameExit = observeEnabled && obs.gameExitCommand != null;
  gamemodeLibPath = lib.makeLibraryPath [pkgs.gamemode.lib pkgs.pkgsi686Linux.gamemode.lib];
  # Steam Linux Runtime (pressure-vessel) overlays its own /usr/lib over the
  # FHS env, so the libgamemode/libgamemodeauto we ship via extraLibraries are
  # invisible inside SLR. /nix/store IS bind-mounted in, so we resolve gamemode
  # via absolute store paths and pin LD_LIBRARY_PATH so the loader selects the
  # matching ELF class for each Steam/Proton process.
  gamemoderun-slr = pkgs.writeShellScriptBin "gamemoderun" ''
    ${lib.optionalString observeLaunchIntent ''
      STEAM_APP_ID="''${SteamAppId:-''${STEAM_COMPAT_APP_ID:-}}"
      export STEAM_APP_ID
      ( ${obs.launchIntentCommand} ) </dev/null >/dev/null 2>&1 || true
    ''}
    ${
      if observeGameExit
      then ''
        canix_harbor_exit_emitted=0
        emit_game_exit() {
          if [ "$canix_harbor_exit_emitted" = 0 ]; then
            canix_harbor_exit_emitted=1
            STEAM_APP_ID="''${SteamAppId:-''${STEAM_COMPAT_APP_ID:-}}"
            export STEAM_APP_ID
            ( LD_PRELOAD="" ${obs.gameExitCommand} ) </dev/null >/dev/null 2>&1 || true
          fi
        }
        trap emit_game_exit EXIT
        ${
          if prepared
          then ''
            ${lib.getExe amc} prepare --profile "''${AMC_GAME_PROFILE:-game}" \
              --payload-env "LD_LIBRARY_PATH=${gamemodeLibPath}''${LD_LIBRARY_PATH:+:}''${LD_LIBRARY_PATH-}" \
              --payload-env "LD_PRELOAD=libgamemodeauto.so.0''${LD_PRELOAD:+:}''${LD_PRELOAD-}" -- "$@"
            rc=$?
          ''
          else ''
            (
              export LD_LIBRARY_PATH="${gamemodeLibPath}''${LD_LIBRARY_PATH:+:}''${LD_LIBRARY_PATH-}"
              export LD_PRELOAD="libgamemodeauto.so.0''${LD_PRELOAD:+:}''${LD_PRELOAD-}"
              exec "$@"
            )
            rc=$?
          ''
        }
        emit_game_exit
        exit "$rc"
      ''
      else if prepared
      then ''
        # GameMode registration must happen after admission: preloading the gate
        # itself would freeze the operations it is waiting to drain.
        exec ${lib.getExe amc} prepare --profile "''${AMC_GAME_PROFILE:-game}" \
          --payload-env "LD_LIBRARY_PATH=${gamemodeLibPath}''${LD_LIBRARY_PATH:+:}''${LD_LIBRARY_PATH-}" \
          --payload-env "LD_PRELOAD=libgamemodeauto.so.0''${LD_PRELOAD:+:}''${LD_PRELOAD-}" -- "$@"
      ''
      else ''
        export LD_LIBRARY_PATH="${gamemodeLibPath}''${LD_LIBRARY_PATH:+:}''${LD_LIBRARY_PATH-}"
        export LD_PRELOAD="libgamemodeauto.so.0''${LD_PRELOAD:+:}''${LD_PRELOAD-}"
        exec "$@"
      ''
    }
  '';
  steamColdObserveWrapper = pkgs.writeShellScript "steam-cold-observe" ''
    payload=$1
    shift
    steam_pid_file="''${HOME}/.steam/steam.pid"
    steam_pipe="''${HOME}/.steam/steam.pipe"
    cold_start=1
    if [ -r "$steam_pid_file" ]; then
      existing_pid=$(${pkgs.coreutils}/bin/cat "$steam_pid_file" 2>/dev/null || true)
      if [ -n "$existing_pid" ] && kill -0 "$existing_pid" 2>/dev/null; then
        cold_start=0
      fi
    fi
    if [ "$cold_start" = 1 ]; then
      ${lib.optionalString (obs.coldClientStartCommand != null) ''
      ( ${obs.coldClientStartCommand} ) </dev/null >/dev/null 2>&1 || true
    ''}
      ${lib.optionalString (obs.coldClientReadyCommand != null) ''
      (
        deadline=${toString obs.coldClientReadyTimeoutSeconds}
        elapsed=0
        while [ "$elapsed" -lt "$deadline" ]; do
          if [ -r "$steam_pid_file" ] && [ -e "$steam_pipe" ]; then
            live_pid=$(${pkgs.coreutils}/bin/cat "$steam_pid_file" 2>/dev/null || true)
            if [ -n "$live_pid" ] && kill -0 "$live_pid" 2>/dev/null; then
              break
            fi
          fi
          ${pkgs.coreutils}/bin/sleep 1
          elapsed=$((elapsed + 1))
        done
        ( ${obs.coldClientReadyCommand} ) </dev/null >/dev/null 2>&1 || true
      ) </dev/null >/dev/null 2>&1 &
    ''}
    fi
    ${
      if prepared
      then ''exec ${lib.getExe amc} prepare --profile steam -- "$payload" "$@"''
      else ''exec "$payload" "$@"''
    }
  '';
in {
  options.harbor-game = {
    steam = {
      enable = lib.mkEnableOption "Steam with GameMode and optional admission control";
      extraArgs = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Extra arguments passed to the Steam client (steam.override extraArgs).";
      };
      extraEnv = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = {};
        description = "Extra environment for the Steam FHS env (steam.override extraEnv).";
      };
      amc.package = lib.mkOption {
        type = lib.types.nullOr lib.types.package;
        default = null;
        description = "AMC admission-control package. When set, Steam and the gamemoderun shim start through `amc prepare`.";
      };
      observe = {
        enable = lib.mkEnableOption "passive observation hooks on cold Steam startup and gamemoderun game launches (independent of AMC admission)";
        coldClientStartCommand = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Non-blocking command run immediately before launching a cold Steam client (skipped when Steam is already running).";
        };
        coldClientReadyCommand = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Non-blocking command run once a cold Steam client is ready (or after coldClientReadyTimeoutSeconds), ensuring idle Steam is not treated as active.";
        };
        coldClientReadyTimeoutSeconds = lib.mkOption {
          type = lib.types.ints.positive;
          default = 60;
          description = "Upper bound in seconds before the cold-Steam readiness watcher emits coldClientReadyCommand and exits.";
        };
        launchIntentCommand = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Non-blocking pre-exec command run inside the gamemoderun shim before starting a game payload.";
        };
        gameExitCommand = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Non-blocking post-exit command run when a gamemoderun-wrapped game payload exits, preserving the payload exit status.";
        };
      };
    };
    ntsync.enable = lib.mkEnableOption "the ntsync kernel module (Wine NT synchronization)";
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.steam.enable {
      programs.steam = {
        enable = true;
        package = lib.mkDefault ((pkgs.steam.override {
            inherit (cfg.steam) extraArgs extraEnv;
            extraLibraries = pkgs: [pkgs.gamemode.lib pkgs.pkgsi686Linux.gamemode.lib];
          }).overrideAttrs (old:
            lib.optionalAttrs (prepared || observeColdSteam) {
              nativeBuildInputs = (old.nativeBuildInputs or []) ++ [pkgs.makeWrapper];
              # `pkgs.steam` is a `buildFHSEnv` derivation whose `buildCommand`
              # bypasses `fixupPhase`/`postFixup`; append the wrapper to
              # `buildCommand` so `$out/bin/steam` is actually wrapped.
              buildCommand =
                (old.buildCommand or "")
                + (
                  if observeColdSteam
                  then ''
                    mv "$out/bin/steam" "$out/bin/steam-harbor-payload"
                    makeWrapper ${steamColdObserveWrapper} "$out/bin/steam" \
                      --add-flags "$out/bin/steam-harbor-payload"
                  ''
                  else ''
                    mv "$out/bin/steam" "$out/bin/steam-amc-payload"
                    makeWrapper ${lib.getExe amc} "$out/bin/steam" \
                      --add-flags "prepare --profile steam -- $out/bin/steam-amc-payload"
                  ''
                );
            }));
        # gamemoderun-slr must come first so it shadows pkgs.gamemode's
        # gamemoderun on PATH inside the Steam FHS.
        extraPackages = [gamemoderun-slr pkgs.gamemode] ++ lib.optional prepared amc;
        protontricks.enable = true;
      };
      programs.gamemode.enable = true;

      # Steam respawns steamwebhelper children that the kernel OOM-kills, so a
      # memory crunch turns one dead helper into a respawn storm that keeps
      # eating memory. Kill the whole Steam cgroup on the first OOM event;
      # Restart=no (from the generated autostart unit) prevents respawn. The
      # base unit is created at runtime by systemd-xdg-autostart-generator, so
      # it must be overridden as a drop-in.
      systemd.user.services."app-steam@autostart" = {
        overrideStrategy = "asDropin";
        serviceConfig.OOMPolicy = "kill";
      };
    })

    # The kernel creates /dev/ntsync with mode 0666 (drivers/misc/ntsync.c) and
    # systemd ships no rule for it, so no udev rule is needed.
    (lib.mkIf cfg.ntsync.enable {boot.kernelModules = ["ntsync"];})
  ];
}
