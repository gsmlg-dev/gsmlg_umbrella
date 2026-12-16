{ pkgs, lib, config, inputs, ... }:

let
  pkgs-stable = import inputs.nixpkgs-stable { system = pkgs.stdenv.system; };
  pkgs-unstable = import inputs.nixpkgs-unstable { system = pkgs.stdenv.system; };
in
{
  env.GREET = "GSMLG Umbrella";
  env.NODE_PATH = "${config.git.root}/deps";

  packages = with pkgs-stable; [
    git
    figlet
    lolcat
    watchman
    pkgs-unstable.rustc
    pkgs-unstable.cargo
    perl
    cmake
    beam28Packages.elixir-ls
    vips          # libvips for image processing (gsmlg_storage)
    pkg-config    # needed by Vix NIF to find libvips
  ] ++ lib.optionals stdenv.isLinux [
    inotify-tools
  ];

  languages.elixir.enable = true;
  languages.elixir.package = pkgs-stable.beam28Packages.elixir_1_18;

  languages.javascript.enable = true;
  languages.javascript.package = pkgs-unstable.nodejs_26; # primary Node.js LTS toolchain
  languages.javascript.pnpm.enable = true;

  env.AWS_ACCESS_KEY_ID = "minioadmin";
  env.AWS_SECRET_ACCESS_KEY = "minioadmin";
  env.AWS_ENDPOINT_URL = "http://localhost:9000";
  env.AWS_REGION = "us-east-1";

  processes.gsmlg-umbrella = {
    exec = "exec dev-server";
    after = [ "devenv:processes:postgres" ];
    ready = {
      exec = ''
        for url in \
          "http://127.0.0.1:''${GSMLG_WEB__PORT:-4110}/" \
          "http://127.0.0.1:''${GSMLG_ADMIN_WEB__PORT:-4111}/sign_in" \
          "http://127.0.0.1:''${GSMLG_GAO_KNOWLEDGE__LISTENER_PORT:-9030}/health/ready"
        do
          ${pkgs-stable.curl}/bin/curl --noproxy '*' --fail --silent --max-time 5 --output /dev/null "$url" || exit 1
        done
      '';
      period = 3;
      probe_timeout = 18;
    };
  };

  # PostgreSQL database service
  services.postgres = {
    enable = true;
    package = pkgs-stable.postgresql_16;
    listen_addresses = "";  # Empty string = Unix socket only
    port = 5433;
    initialScript = ''
      CREATE USER gsmlg_dev WITH PASSWORD 'gsmlg_dev' CREATEDB;
      CREATE DATABASE gsmlg_dev OWNER gsmlg_dev;
      CREATE DATABASE gsmlg_test OWNER gsmlg_dev;
    '';
  };

  # Keep PostgreSQL in the supervised process so restart waits for shutdown.
  processes.postgres.exec = lib.mkForce "exec start-postgres";

  # DATABASE_URL for Ecto. services.postgres exports PGHOST/PGPORT for its
  # runtime socket; dev config falls back to this URL when that socket is absent.
  env.DATABASE_URL = "postgres://gsmlg_dev:gsmlg_dev@localhost/gsmlg_dev";

  scripts.hello.exec = ''
    figlet -w 120 $GREET | lolcat
  '';

  scripts.bootstrap-ess.exec = ''
    bash "${config.git.root}/scripts/bootstrap_ess.sh"
  '';

  scripts.db-setup.exec = ''
    set -e
    bootstrap-ess
    echo "Setting up database..."
    mix ecto.create
    mix ecto.migrate
    echo "Database setup complete!"
  '';

  scripts.dev-server.exec = ''
    exec bash "${config.git.root}/scripts/dev/server.sh"
  '';

  enterShell = ''
    hello
    echo "PostgreSQL socket: $PGHOST:$PGPORT"
  '';

}
