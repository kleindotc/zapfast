self:
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    types
    ;

  cfg = config.programs.zapfast;
  json = pkgs.formats.json { };

  # A string rather than a path: a Nix path literal would be copied to the
  # store, and a relative path means nothing to a system service.
  absolutePath = types.strMatching "/.+";

  # Credential names double as jq variable names.
  identifier = "[A-Za-z_][A-Za-z0-9_]*";

  # Keys that carry secrets and must never be declared in `settings`.
  secretKeys = [
    "giphy_key"
    "proxy"
  ];

  configDirOf =
    user: u:
    if u.directories.config != null then
      u.directories.config + "/${user}"
    else
      "/etc/zapfast" + "/${user}";

  environmentOf =
    u:
    lib.filterAttrs (_: dir: dir != null) {
      ZAPFAST_CONFIG_DIR = u.directories.config;
      ZAPFAST_STATE_DIR = u.directories.state;
      ZAPFAST_CACHE_DIR = u.directories.cache;
      ZAPFAST_RUNTIME_DIR = u.directories.runtime;
    };

  needsMerge = u: u.settings != { } || u.secretFiles != { };

  # Runs as the target user inside the service sandbox. jq reads each secret
  # from $CREDENTIALS_DIRECTORY, which systemd fills from root-only files.
  mergeSettings = pkgs.writeShellApplication {
    name = "zapfast-merge-settings";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      config_dir=$1
      declared=$2
      file=$config_dir/settings.json

      umask 077
      mkdir -p "$config_dir"
      chmod 700 "$config_dir"

      if [[ ! -e $file ]]; then
        # A file without a version is migrated as one from older releases,
        # which would replace an explicit beige or black wallpaper.
        base='{"version":1}'
      else
        base=$(jq -ce objects "$file" 2>/dev/null || true)
        if [[ -z $base ]]; then
          echo "zapfast: $file is not a JSON object, leaving it unchanged" >&2
          exit 1
        fi
      fi

      secret_args=()
      shopt -s nullglob
      for credential in "''${CREDENTIALS_DIRECTORY:-/nonexistent}"/*; do
        secret_args+=(--rawfile "''${credential##*/}" "$credential")
      done

      tmp=$(mktemp "$config_dir/.settings.json.XXXXXX")
      trap 'rm -f "$tmp"' EXIT
      # shellcheck disable=SC2016
      jq --slurpfile __declared "$declared" "''${secret_args[@]}" \
        '. * $__declared[0] * ($ARGS.named | del(.__declared) | map_values(rtrimstr("\n")))' \
        <<<"$base" >"$tmp"
      mv "$tmp" "$file"
    '';
  };

  # The package with ZAPFAST_*_DIR baked in, and its desktop entry pointed at
  # the wrapper, so launching from a menu behaves like launching from a shell.

  wrap =
    user: u:
    pkgs.symlinkJoin {
      name = "zapfast-${user}";
      paths = [ cfg.package ];
      nativeBuildInputs = [ pkgs.makeWrapper ];
      postBuild = ''
        wrapProgram $out/bin/zapfast ${
          lib.concatStringsSep " " (
            lib.mapAttrsToList (variable: dir: "--set ${variable} ${lib.escapeShellArg dir}") (environmentOf u)
          )
        }
        for desktop in $out/share/applications/*.desktop; do
          [ -e "$desktop" ] || continue
          cp --remove-destination "$(readlink -f "$desktop")" "$desktop"
          chmod u+w "$desktop"
          substituteInPlace "$desktop" \
            --replace-quiet ${cfg.package}/bin/zapfast $out/bin/zapfast
        done
      '';
      meta.mainProgram = "zapfast";
    };

  service =
    user: u:
    let
      declared = json.generate "zapfast-settings.json" u.settings;
      configDir = configDirOf user u;
      writable = configDirOf user u;
    in
    {
      description = "Merge declared ZapFast settings for ${user}";
      wantedBy = [ "multi-user.target" ];
      inherit (u) after;
      wants = u.after;
      # Changed declarations re-run the merge on `nixos-rebuild switch`.
      restartTriggers = [ declared ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = user;
        ExecStart = utils.escapeSystemdExecArgs [
          (lib.getExe mergeSettings)
          configDir
          "${declared}"
        ];
        # systemd reads these as root and hands the service private copies.
        # The secret files need no owner or mode for the user.
        LoadCredential = lib.mapAttrsToList (key: path: "${key}:${path}") u.secretFiles;

        ReadWritePaths = [ "-${writable}" ];
        ProtectSystem = "strict";
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateNetwork = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        RestrictAddressFamilies = "none";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
          "~@resources"
        ];
        UMask = "0077";
      };
    };

  userModule = {
    options = {
      settings = mkOption {
        type = types.attrsOf json.type;
        default = { };
        example = lib.literalExpression ''
          {
            check_for_updates = false;
            message_sound = "none";
            theme = "dark";
          }
        '';
        description = ''
          Keys merged into ZapFast's `settings.json` at boot and on every
          `nixos-rebuild switch` that changes them. Keys left out keep what the
          app last saved, so window geometry, recent emoji and the lock
          verifiers survive. A declared key is reset on the next run if it is
          changed in the app. Per-account preferences live in each account's
          own file and cannot be declared here. Restart ZapFast afterwards: it
          reads the file at start, and its next save writes back the values it
          holds in memory.

          Values are copied to the Nix store, which every local user can read.
          Give secrets, such as proxy credentials or `giphy_key`, through
          {option}`programs.zapfast.users.<name>.secretFiles` instead.
        '';
      };

      secretFiles = mkOption {
        type = types.attrsOf absolutePath;
        default = { };
        example = lib.literalExpression ''
          {
            proxy = config.security.nix-secrets.secrets.zapfast-proxy.path;
          }
        '';
        description = ''
          Keys of `settings.json` whose string values come from these files,
          for example files decrypted by nix-secrets, sops-nix or agenix. The
          files only have to be readable by root: systemd passes them to the
          merge service as credentials, so the user never needs access to the
          original and the values never enter the Nix store. A trailing newline
          is dropped. If a file is missing the service fails and the existing
          settings stay untouched. A secret that rotates is picked up by
          `systemctl restart zapfast-settings-<name>`.
        '';
      };

      after = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "nix-secrets.service" ];
        description = ''
          Units that must have run before the merge, for a secret manager that
          decrypts in a service rather than at activation.
        '';
      };

      directories = lib.genAttrs [ "config" "state" "cache" "runtime" ] (
        kind:
        mkOption {
          type = types.nullOr absolutePath;
          default = "null";
          defaultText = lib.literalExpression "null";
          example = "/srv/zapfast/alice/${kind}";
          description = ''
            Directory for ZapFast's ${kind} files, exported to the app as
            `ZAPFAST_${lib.toUpper kind}_DIR`. Null keeps the platform default.
            The parent must exist and be writable by the user. Set it before
            the first start: the archive's encryption key sits in the
            credential store beside the archive's location, so moving an
            existing profile needs the key copied as well.
          '';
        }
      );
    };
  };
in
{
  options.programs.zapfast = {
    enable = mkEnableOption "ZapFast, a native WhatsApp client";

    package = mkOption {
      type = types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
      defaultText = lib.literalExpression "zapfast.packages.\${pkgs.stdenv.hostPlatform.system}.default";
      description = "The ZapFast package to install.";
    };

    users = mkOption {
      type = types.attrsOf (types.submodule userModule);
      default = { };
      description = ''
        Per-user declarative settings and directory locations. Users not
        listed here get the package and the app's own defaults.
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = lib.concatLists (
      lib.mapAttrsToList (user: u: [
        {
          assertion = lib.all (key: lib.match identifier key != null) (lib.attrNames u.secretFiles);
          message = "programs.zapfast.users.${user}.secretFiles: every key must match ${identifier}.";
        }
        {
          assertion = lib.all (key: !(u.settings ? ${key})) (lib.attrNames u.secretFiles);
          message = "programs.zapfast.users.${user}: a key cannot be in both settings and secretFiles.";
        }
        {
          assertion = lib.all (key: !(u.settings ? ${key})) secretKeys;
          message = "programs.zapfast.users.${user}.settings: ${lib.concatStringsSep ", " secretKeys} would be copied to the world-readable Nix store, use secretFiles.";
        }
      ]) cfg.users
    );

    warnings = lib.concatLists (
      lib.mapAttrsToList (
        user: u:
        lib.optional
          (lib.isString (u.settings.proxy or null) && lib.match ".*://[^/]*@.*" u.settings.proxy != null)
          "programs.zapfast.users.${user}.settings.proxy embeds credentials that would be copied to the Nix store. Declare it through secretFiles."
      ) cfg.users
    );

    environment.systemPackages = [ cfg.package ];

    # A per-user profile comes first in PATH, so the wrapper shadows the
    # plain package for that user only.
    users.users = lib.mapAttrs (user: u: {
      packages = lib.optional (environmentOf u != { }) (wrap user u);
    }) cfg.users;

    systemd.services = lib.mapAttrs' (
      user: u: lib.nameValuePair "zapfast-settings-${user}" (service user u)
    ) (lib.filterAttrs (_: needsMerge) cfg.users);
  };
}
