defmodule Mix.Tasks.BrandoShopify.Gen.AppConfigTest do
  @moduledoc """
  Runs the generator against a temporary project and checks the TOML that
  Shopify CLI would deploy. `deploy` removes whatever the file leaves out, so a
  missing key here is a broken app there.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  @tmp Path.join(System.tmp_dir!(), "brando_shopify_gen_app_config_test")

  setup do
    File.rm_rf!(@tmp)
    File.mkdir_p!(@tmp)

    File.write!(Path.join(@tmp, "mix.exs"), """
    defmodule DemoAppConfig.MixProject do
      use Mix.Project
      def project, do: [app: :demo_app_config, version: "0.1.0"]
    end
    """)

    on_exit(fn -> File.rm_rf!(@tmp) end)

    %{}
  end

  defp generate(args) do
    Mix.Project.in_project(:demo_app_config, @tmp, fn _module ->
      capture_io(fn -> Mix.Tasks.BrandoShopify.Gen.AppConfig.run(args) end)
    end)
  end

  defp read(file \\ "shopify.app.toml"), do: File.read!(Path.join(@tmp, file))

  @base ["--client-id", "abc123", "--name", "Nettsiden demo.no"]

  test "writes the scopes, API version and a non-embedded app" do
    generate(@base)
    toml = read()

    assert toml =~ ~s(client_id = "abc123")
    assert toml =~ ~s(name = "Nettsiden demo.no")
    assert toml =~ "embedded = false"
    assert toml =~ ~s(scopes = "#{Enum.join(BrandoShopify.admin_scopes(), ",")}")
    assert toml =~ ~s(api_version = "#{BrandoShopify.api_version()}")
  end

  test "without an OAuth host it uses Shopify managed installation" do
    generate(@base)
    toml = read()

    assert toml =~ "use_legacy_install_flow = false"
    refute toml =~ "[auth]"
    assert toml =~ ~s(application_url = "https://example.com")
  end

  test "OAuth hosts become callback URLs and turn on the legacy install flow" do
    generate(
      @base ++
        ["--oauth-host", "https://staging.demo.no/", "--oauth-host", "https://demo.no"]
    )

    toml = read()

    assert toml =~ "use_legacy_install_flow = true"
    assert toml =~ ~s("https://staging.demo.no/admin/shopify/oauth/callback",)
    assert toml =~ ~s("https://demo.no/admin/shopify/oauth/callback"\n])
    assert toml =~ ~s(application_url = "https://staging.demo.no")
  end

  test "declares every handled topic when given a webhooks URL" do
    generate(@base ++ ["--webhooks-url", "https://demo.no/shopify/webhooks"])
    toml = read()

    assert toml =~ "[[webhooks.subscriptions]]"
    assert toml =~ ~s(uri = "https://demo.no/shopify/webhooks")

    for topic <- BrandoShopify.webhook_topics() do
      assert toml =~ ~s("#{topic}"), "missing #{topic}"
    end
  end

  test "--config names the file for that environment" do
    generate(@base ++ ["--config", "staging"])
    assert File.exists?(Path.join(@tmp, "shopify.app.staging.toml"))
  end

  test "leaves an existing file alone unless forced" do
    generate(@base)
    generate(["--client-id", "other", "--name", "Other"])
    assert read() =~ "abc123"

    generate(["--client-id", "other", "--name", "Other", "--force"])
    assert read() =~ ~s(client_id = "other")
  end

  test "escapes quotes in the name" do
    generate(["--client-id", "abc", "--name", ~s(Say "hi")])
    assert read() =~ ~s(name = "Say \\"hi\\"")
  end

  test "rejects what Shopify would reject later" do
    assert_raise Mix.Error, ~r/--client-id is required/, fn -> generate(["--name", "X"]) end

    assert_raise Mix.Error, ~r/allows 30/, fn ->
      generate(["--client-id", "a", "--name", String.duplicate("x", 31)])
    end

    assert_raise Mix.Error, ~r/https/, fn ->
      generate(@base ++ ["--oauth-host", "http://demo.no"])
    end

    assert_raise Mix.Error, ~r/legacy install flow/, fn ->
      generate(
        @base ++
          [
            "--oauth-host",
            "https://demo.no",
            "--webhooks-url",
            "https://demo.no/shopify/webhooks"
          ]
      )
    end

    assert_raise Mix.Error, ~r/origin/, fn ->
      generate(@base ++ ["--oauth-host", "https://demo.no/admin"])
    end
  end
end
