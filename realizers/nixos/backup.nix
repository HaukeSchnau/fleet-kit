# Realizes a host's backup from its entry of fleet.json, in the restic job `fleetModel.backup.job`:
# what the job reads and leaves out, consistent copies of its SQLite databases, dumps of its
# PostgreSQL databases, and a check that leaves out live databases no state declares. The job's
# repository, password and schedule come from the module that creates it.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.fleetModel.backup;
  plan = config.fleetModel.self.backup;
  inherit (cfg) job;
  backup = config.services.restic.backups.${job};
  unit = "restic-backups-${job}";
  runtime = "/run/${unit}";
  staging = "/var/backup/sqlite";
  undeclared = "${runtime}/undeclared-databases";
  unstaged = "${runtime}/unstaged-databases";
  script = "${pkgs.python3}/bin/python3 -I ${./backup-databases.py}";
  # Where postgresqlBackup puts each database's dump, and the previous one, which is all a failed
  # dump leaves.
  dumps =
    let
      pg = config.services.postgresqlBackup;
      suffix =
        {
          none = "";
          gzip = ".gz";
          zstd = ".zstd";
        }
        .${pg.compression};
    in
    lib.concatMap (db: [
      "${pg.location}/${db}.sql${suffix}"
      "${pg.location}/${db}.prev.sql${suffix}"
    ]) plan.postgres;

  # The job's exclude files, other than the one the check writes. The unit's command line splits
  # an argument at its spaces.
  excludeFiles =
    let
      args = lib.concatMap (a: lib.filter (w: w != "") (lib.splitString " " a)) backup.extraBackupArgs;
    in
    lib.filter (f: f != undeclared) (
      lib.concatLists (
        lib.imap0 (
          i: a:
          if a == "--exclude-file" && i + 1 < lib.length args then
            [ (lib.elemAt args (i + 1)) ]
          else if lib.hasPrefix "--exclude-file=" a then
            [ (lib.removePrefix "--exclude-file=" a) ]
          else
            [ ]
        ) args
      )
    );

  stage = pkgs.writeShellScript "${unit}-stage-databases" ''
    exec ${script} stage --into ${staging} --copier ${./sqlite-backup.py} \
      ${lib.concatMapStringsSep " " (db: "--dump-unit postgresqlBackup-${db}.service") plan.postgres} \
      --systemctl ${config.systemd.package}/bin/systemctl \
      --record ${unstaged} ${lib.escapeShellArgs plan.sqlite}
  '';
  check = pkgs.writeShellScript "${unit}-check-databases" ''
    exec ${script} check --paths-from ${runtime}/includes \
      --exclude-file ${pkgs.writeText "${unit}-excludes" (lib.concatLines backup.exclude)} \
      ${lib.concatMapStringsSep " " (f: "--exclude-file ${lib.escapeShellArg f}") excludeFiles} \
      --staged ${staging} ${
        lib.concatMapStringsSep " " (s: "--staged ${lib.escapeShellArg s}") cfg.staged
      } \
      --write-excludes ${undeclared} --unstaged ${unstaged} --job ${lib.escapeShellArg job} \
      ${lib.optionalString (cfg.metrics != null) "--metrics ${cfg.metrics}/${unit}-databases.prom"}
  '';

  states =
    config.fleetModel.self.state
    ++ lib.concatMap (
      id: config.fleetModel.resolved.instances.${id}.state
    ) config.fleetModel.self.instances;
in
{
  options.fleetModel.backup = {
    job = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "The `services.restic.backups` entry that takes the host's state. Null leaves the host's backup alone.";
    };
    staged = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Directories that other modules' preparation of the job fills with consistent copies, which the check for live databases skips.";
    };
    metrics = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Directory of node exporter's textfile collector. Each run writes `restic_backup_undeclared_databases`
        and `restic_backup_unstaged_databases` there, labelled with the job's name.
      '';
    };
  };

  config = lib.mkIf (job != null) (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = lib.all (st: st.backup != "hourly") states;
            message = "The backup realizer runs one job a day; hourly state isn't realized yet: ${
              toString (map (st: st.path or st.database) (lib.filter (st: st.backup == "hourly") states))
            }.";
          }
        ];
        services.restic.backups.${job} = {
          paths = plan.paths;
          exclude = plan.exclude;
          extraBackupArgs = [
            "--exclude-file"
            undeclared
          ];
        };
        # After the job's own preparation, so the check sees the paths it reads and the copies the
        # preparation made. Staging also runs the dumps, so their results are this backup's.
        systemd.services.${unit}.serviceConfig.ExecStartPre = lib.mkOrder 2000 (
          lib.optional (plan.sqlite != [ ] || plan.postgres != [ ]) stage ++ [ check ]
        );
      }

      (lib.mkIf (plan.sqlite != [ ]) {
        services.restic.backups.${job}.paths = [ staging ];
      })

      (lib.mkIf (plan.postgres != [ ]) {
        assertions = [
          {
            assertion = config.services.postgresql.enable;
            message = "fleet.json declares PostgreSQL databases (${toString plan.postgres}) on a host without PostgreSQL.";
          }
        ];
        services.postgresqlBackup = {
          enable = true;
          databases = plan.postgres;
        };
        # Each declared database's dumps, rather than whatever else the directory holds.
        services.restic.backups.${job}.paths = dumps;
      })
    ]
  );
}
