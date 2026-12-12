defmodule OpgewektAgent.Status.PageTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Status.Page

  @status %{
    connection: :connected,
    problem: nil,
    claim: nil,
    site_id: nil,
    hardware_id: "pi-123",
    config_version: 3,
    plan_version: nil,
    plan_expires_at: nil,
    control: "off"
  }

  test "shows the claim code while the box isn't linked" do
    html =
      Page.render(%{
        @status
        | claim: %{"code" => "ABCD-EFGH", "expires_at" => "2026-11-29T12:00:00Z"}
      })

    assert html =~ "ABCD-EFGH"
    assert html =~ "not linked yet"
    assert html =~ "v3"
  end

  test "hides the claim code once linked, shows problems escaped" do
    html =
      Page.render(%{
        @status
        | site_id: "s1",
          claim: %{"code" => "ABCD-EFGH"},
          problem: "<b>bad</b>"
      })

    refute html =~ "ABCD-EFGH"
    assert html =~ "&lt;b&gt;bad&lt;/b&gt;"
  end

  test "shows the box name once known" do
    refute Page.render(@status) =~ "Box name"

    html = Page.render(Map.put(@status, :name, "opg-7k3m9x"))
    assert html =~ "Box name"
    assert html =~ "opg-7k3m9x"
  end
end
