import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/mcp_registry start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :mcp_registry, McpRegistryWeb.Endpoint, server: true
end

config :mcp_registry, McpRegistryWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if config_env() in [:dev, :prod] do
  # Requires a key issued by the project owner before the server will run at
  # all -- including a plain `mix phx.server` right after cloning. Skipped in
  # :test so `mix test` and CI stay frictionless.
  # Note this is not real protection: the source is Apache 2.0 licensed, so
  # anyone with the code has the legal right to delete this check in their
  # own copy. It only stops a naive install with no key or the wrong one --
  # ask the project owner for a key rather than guessing.
  license_key =
    System.get_env("MCP_REGISTRY_LICENSE_KEY") ||
      raise """
      environment variable MCP_REGISTRY_LICENSE_KEY is missing.
      Ask the project owner for a key.
      """

  license_key_hash = :crypto.hash(:sha256, license_key) |> Base.encode16(case: :lower)
  expected_license_key_hash = "16d8ca73c1074961a9f0865ecd928b970785b0d176c9e71db9dca029c904c557"

  unless Plug.Crypto.secure_compare(license_key_hash, expected_license_key_hash) do
    raise """
    MCP_REGISTRY_LICENSE_KEY does not match the expected key.
    Ask the project owner for a key.
    """
  end
end

# --- Geo blocking ------------------------------------------------------------
# Cities refused at the endpoint, before anything else runs. Every rule key has
# to match, because a city name alone is not unique.
#
# The source is DB-IP's free city database, which needs no account and no
# licence key, so this is live on a fresh deploy. Set GEOIP_SOURCE=maxmind with
# MAXMIND_LICENSE_KEY to use MaxMind instead; the rules below work with either.
#
# A rule value may list several spellings, and here it has to: MaxMind records
# the subdivision as "CA" and DB-IP as "California". Naming only one of them
# would match only one database, and would fail silently against the other.
# Not in :test -- otherwise every `mix test` run downloads 57MB. The plug's own
# tests inject a database response instead, so the matching rules stay covered.
config :mcp_registry, :geo_block,
  loader: :geoip_city,
  source: if(System.get_env("GEOIP_SOURCE") == "maxmind", do: :maxmind, else: :dbip),
  license_key: System.get_env("MAXMIND_LICENSE_KEY"),
  # OFF unless GEO_BLOCK_ENABLED=true. Loading the city database cost about
  # 179MB resident and the production box could not carry it alongside
  # Postgres: the kernel reclaimed memory, every database-backed route hung,
  # and the site was down while /nope -- the one route that touches no
  # database -- kept answering. Do not turn this on again until the box has
  # headroom for it, or until the lookup moves out of this VM.
  cities:
    if(config_env() == :test or System.get_env("GEO_BLOCK_ENABLED") != "true",
      do: [],
      else: [
        %{
          city: "Mountain View",
          subdivision: ["California", "CA"],
          country: ["United States", "US"]
        }
      ]
    )

# On unless PROBE_ENABLED says otherwise: shipping this inert would leave the
# tool data exactly as empty as it was.
config :mcp_registry, :probe,
  enabled: System.get_env("PROBE_ENABLED", "true") not in ~w(false 0),
  batch_size: String.to_integer(System.get_env("PROBE_BATCH_SIZE", "50")),
  concurrency: String.to_integer(System.get_env("PROBE_CONCURRENCY", "4"))

# On in production unless DOCUMENTS_ENABLED says otherwise. Never under test,
# where it would fetch real URLs mid-run.
config :mcp_registry, :documents,
  enabled:
    config_env() == :prod and System.get_env("DOCUMENTS_ENABLED", "true") not in ~w(false 0)

if config_env() == :dev do
  # Reload browser tabs when matching files change.
  config :mcp_registry, McpRegistryWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        # Gettext translations
        ~r"priv/gettext/.*\.po$"E,
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/mcp_registry_web/router\.ex$"E,
        ~r"lib/mcp_registry_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :mcp_registry, McpRegistry.Repo,
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :mcp_registry, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :mcp_registry, McpRegistryWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      #
      # PHX_IP=127.0.0.1 keeps the app reachable only through a local reverse proxy.
      ip:
        System.get_env("PHX_IP", "::")
        |> String.to_charlist()
        |> :inet.parse_address()
        |> case do
          {:ok, ip} -> ip
          {:error, _} -> raise "PHX_IP is not a valid IP address"
        end
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :mcp_registry, McpRegistryWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :mcp_registry, McpRegistryWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end

# Runtime settings shared by every environment.
if config_env() == :prod do
  config :mcp_registry, :official_registry,
    sync_enabled: System.get_env("OFFICIAL_REGISTRY_SYNC", "true") not in ~w(false 0)

  # IndexNow and WebSub pushes. On unless DISCOVERY_PUSH is false or 0. The
  # IndexNow key is derived from SECRET_KEY_BASE unless INDEXNOW_KEY is set.
  config :mcp_registry, :discovery,
    enabled: System.get_env("DISCOVERY_PUSH", "true") not in ~w(false 0),
    indexnow_key: System.get_env("INDEXNOW_KEY")
end

# An empty value counts as unset. A deploy that carries the variable over
# without a value would otherwise configure an account ID of "", which is not
# an account: the tag would render `data-site=""` on every page and the
# server-side pings would report to nobody.
if (account_id = System.get_env("SSA_ACCOUNT_ID")) not in [nil, ""] do
  config :mcp_registry, :analytics,
    account_id: account_id,
    project: System.get_env("SSA_PROJECT", "mcp-registry")
end

if token = System.get_env("REGISTRY_PUBLISH_TOKEN") do
  config :mcp_registry, :registry, publish_token: token
end
