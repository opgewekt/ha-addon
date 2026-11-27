defmodule OpgewektAgent.OptionsTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Options

  @moduletag :tmp_dir

  test "reads the options Home Assistant writes", %{tmp_dir: dir} do
    File.write!(
      Path.join(dir, "options.json"),
      ~s({"provisioning_secret": " opw_abc ", "platform_url": "https://app.opgewekt.ai/"})
    )

    assert {:ok, %Options{provisioning_secret: "opw_abc", platform_url: url} = options} =
             Options.load(dir)

    assert url == "https://app.opgewekt.ai"
    assert Options.configured?(options)
  end

  test "defaults when the add-on isn't configured yet", %{tmp_dir: dir} do
    assert {:ok,
            %Options{provisioning_secret: nil, platform_url: "https://app.opgewekt.ai"} = options} =
             Options.load(dir)

    refute Options.configured?(options)

    assert {:ok, %Options{provisioning_secret: nil}} =
             Options.parse(%{"provisioning_secret" => " "})
  end

  test "only allows https, and http for localhost" do
    assert {:error, _} = Options.parse(%{"platform_url" => "http://app.opgewekt.ai"})
    assert {:error, _} = Options.parse(%{"platform_url" => "ftp://x"})
    assert {:ok, _} = Options.parse(%{"platform_url" => "http://localhost:4013"})
  end

  test "rejects files that aren't a JSON object", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "options.json"), "[1, 2]")
    assert {:error, _} = Options.load(dir)
  end

  test "never shows the secret" do
    {:ok, options} = Options.parse(%{"provisioning_secret" => "opw_very_secret"})
    refute inspect(options) =~ "opw_very_secret"
  end

  test "control is off by default, and only off, dry_run or on" do
    assert {:ok, %Options{control: "off"}} = Options.parse(%{})
    assert {:ok, %Options{control: "on"}} = Options.parse(%{"control" => "on"})
    assert {:ok, %Options{control: "dry_run"}} = Options.parse(%{"control" => "dry_run"})
    assert {:error, "control must be off, dry_run or on"} = Options.parse(%{"control" => "yes"})
  end
end
