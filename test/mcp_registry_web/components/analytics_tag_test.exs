defmodule McpRegistryWeb.AnalyticsTagTest do
  # Not async: these tests switch the analytics account on and off in the
  # application environment, which every other test process reads too.
  use McpRegistryWeb.ConnCase, async: false

  import Phoenix.Template, only: [render_to_string: 4]

  @loader "https://seriouslysimpleanalytics.com/wa.js"
  @account "acct_testaccount"

  setup do
    original = Application.get_env(:mcp_registry, :analytics)
    on_exit(fn -> Application.put_env(:mcp_registry, :analytics, original) end)
    :ok
  end

  defp configure(account_id) do
    Application.put_env(:mcp_registry, :analytics,
      account_id: account_id,
      project: "mcp-registry"
    )
  end

  # The site has two <head>s: the root layout and the standalone error page.
  # The tag has to be in both, or 404s go uncounted.
  test "every page through the root layout carries the tag", %{conn: conn} do
    configure(@account)

    html = conn |> get(~p"/servers") |> html_response(200)
    [head] = Regex.run(~r|<head>.*?</head>|s, html)

    assert head =~ @loader
    assert head =~ ~s(data-site="#{@account}")
  end

  test "the error page carries the tag" do
    configure(@account)

    html = render_to_string(McpRegistryWeb.ErrorHTML, "404", "html", [])
    [head] = Regex.run(~r|<head>.*?</head>|s, html)

    assert head =~ @loader
    assert head =~ ~s(data-site="#{@account}")
  end

  test "with no account configured, neither head carries it", %{conn: conn} do
    configure(nil)

    page = conn |> get(~p"/servers") |> html_response(200)
    error = render_to_string(McpRegistryWeb.ErrorHTML, "404", "html", [])

    refute McpRegistry.Analytics.enabled?()
    refute page =~ @loader
    refute error =~ @loader
  end

  # What production was actually shipping: the variable set, but to nothing.
  # A blank ID must not render a tag that reports to no account.
  test "a blank account ID is not an account" do
    configure("")

    refute McpRegistry.Analytics.enabled?()
    refute render_to_string(McpRegistryWeb.ErrorHTML, "404", "html", []) =~ @loader
  end
end
