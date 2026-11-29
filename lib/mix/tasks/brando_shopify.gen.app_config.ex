defmodule Mix.Tasks.BrandoShopify.Gen.AppConfig do
  @shortdoc "Generates shopify.app.toml for the store's Dev Dashboard app"

  @moduledoc """
  Writes the `shopify.app.toml` that Shopify CLI deploys to the Dev Dashboard
  app, so the app's name, scopes, redirect URLs and webhooks live in git rather
  than in a form.

      mix brando_shopify.gen.app_config --client-id 8280eb… --name "Nettsiden example.no"

  Then, from the project root:

      shopify app deploy --no-release --version <name>
      shopify app release --version=<name> --allow-updates

  `deploy` treats the file as the whole truth: anything missing from it is
  removed from the app. For an app that already exists, start from what is live
  instead — `shopify app config link --client-id <id>` writes the file from the
  active version without changing anything — and compare before deploying.

  ## Options

    * `--client-id` (required) — the app's Client ID from the Dev Dashboard.
    * `--name` (required) — what the merchant sees under Apps. Name the website,
      not the package; Shopify caps it at 30 characters.
    * `--oauth-host` — an origin such as `https://example.no` that completes the
      authorization code grant. Repeat it for staging and production. Turns on
      the legacy install flow, without which Shopify never calls the callback.
      Leave it out to use Shopify managed installation and client credentials.
    * `--callback-path` — defaults to `/admin/shopify/oauth/callback`.
    * `--app-url` — where the app's entry under Apps links. Defaults to the
      first `--oauth-host`.
    * `--webhooks-url` — declares the package's topics as app-specific
      subscriptions to this URL. Delete any shop-specific subscriptions to the
      same URL first, or every event arrives twice. Cannot be combined with
      `--oauth-host`: Shopify refuses app-specific webhooks on the legacy
      install flow, so an OAuth host keeps its shop-specific subscriptions
      (`BrandoShopify.Admin.subscribe_webhook/3`).
    * `--config` — writes `shopify.app.<config>.toml` instead, for one app per
      environment; switch with `shopify app config use <config>`.
    * `--force` — overwrite an existing file.
  """

  use Mix.Task

  @default_callback_path "/admin/shopify/oauth/callback"
  @max_name_length 30

  @impl Mix.Task
  def run(args) do
    opts = parse!(args)
    client_id = opts[:client_id] || Mix.raise("--client-id is required")
    name = name!(opts)
    hosts = opts |> Keyword.get_values(:oauth_host) |> Enum.map(&origin!(&1, "--oauth-host"))

    callback_path =
      "/" <> String.trim_leading(opts[:callback_path] || @default_callback_path, "/")

    app_url = opts[:app_url] || List.first(hosts) || "https://example.com"
    webhooks_url = webhooks_url!(opts, hosts)

    toml =
      render(
        client_id: client_id,
        name: name,
        app_url: https!(app_url, "--app-url"),
        redirect_urls: Enum.map(hosts, &(&1 <> callback_path)),
        webhooks_url: webhooks_url
      )

    filename = if opts[:config], do: "shopify.app.#{opts[:config]}.toml", else: "shopify.app.toml"
    write(Path.join(Path.dirname(Mix.Project.project_file()), filename), toml, opts)
  end

  defp parse!(args) do
    {opts, _argv, invalid} =
      OptionParser.parse(args,
        strict: [
          client_id: :string,
          name: :string,
          oauth_host: :keep,
          callback_path: :string,
          app_url: :string,
          webhooks_url: :string,
          config: :string,
          force: :boolean
        ]
      )

    if invalid != [], do: Mix.raise("invalid options: #{inspect(invalid)}")

    opts
  end

  defp name!(opts) do
    name = opts[:name] || Mix.raise("--name is required")

    if String.length(name) > @max_name_length do
      Mix.raise("--name is #{String.length(name)} characters; Shopify allows #{@max_name_length}")
    end

    name
  end

  defp webhooks_url!(opts, hosts) do
    webhooks_url = opts[:webhooks_url] && https!(opts[:webhooks_url], "--webhooks-url")

    # `shopify app deploy` rejects this pairing, but only after the version is
    # assembled; failing here says why before anything reaches Shopify.
    if webhooks_url && hosts != [] do
      Mix.raise("""
      --webhooks-url cannot be combined with --oauth-host: Shopify only allows
      app-specific webhooks with managed installation, and --oauth-host needs the
      legacy install flow. Keep shop-specific subscriptions instead
      (BrandoShopify.Admin.subscribe_webhook/3).
      """)
    end

    webhooks_url
  end

  defp write(destination, toml, opts) do
    relative = Path.relative_to_cwd(destination)

    if File.exists?(destination) and opts[:force] != true do
      Mix.shell().info([:yellow, "* skipping ", :reset, relative, " (exists, use --force)"])
    else
      File.write!(destination, toml)
      Mix.shell().info([:green, "* creating ", :reset, relative])
    end
  end

  @doc false
  def render(assigns) do
    legacy? = assigns[:redirect_urls] != []

    [
      "# Generated by mix brando_shopify.gen.app_config. Deploy with `shopify app deploy`;\n",
      "# anything left out of this file is removed from the app.\n\n",
      "client_id = ",
      string(assigns[:client_id]),
      "\nname = ",
      string(assigns[:name]),
      "\napplication_url = ",
      string(assigns[:app_url]),
      "\nembedded = false\n\n",
      "[access_scopes]\n",
      "scopes = ",
      string(Enum.join(BrandoShopify.admin_scopes(), ",")),
      "\noptional_scopes = [ ]\n",
      "use_legacy_install_flow = #{legacy?}\n",
      redirect_urls(assigns[:redirect_urls]),
      "\n[webhooks]\n",
      "api_version = ",
      string(BrandoShopify.api_version()),
      "\n",
      subscriptions(assigns[:webhooks_url])
    ]
    |> IO.iodata_to_binary()
  end

  defp redirect_urls([]), do: []

  defp redirect_urls(urls) do
    ["\n[auth]\nredirect_urls = [\n", Enum.map_join(urls, ",\n", &("  " <> string(&1))), "\n]\n"]
  end

  defp subscriptions(nil), do: []

  defp subscriptions(url) do
    topics = Enum.map_join(BrandoShopify.webhook_topics(), ",\n", &("    " <> string(&1)))

    [
      "\n  [[webhooks.subscriptions]]\n  topics = [\n",
      topics,
      "\n  ]\n  uri = ",
      string(url),
      "\n"
    ]
  end

  defp string(value) do
    escaped = value |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
    ~s("#{escaped}")
  end

  defp origin!(value, flag) do
    url = https!(value, flag)

    case URI.parse(url) do
      %URI{path: path, query: nil} when path in [nil, "", "/"] -> String.trim_trailing(url, "/")
      _ -> Mix.raise("#{flag} takes an origin such as https://example.no, got #{inspect(value)}")
    end
  end

  defp https!(value, flag) do
    case URI.parse(value) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" -> value
      _ -> Mix.raise("#{flag} must be an https:// URL, got #{inspect(value)}")
    end
  end
end
