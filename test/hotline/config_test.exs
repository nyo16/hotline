defmodule Hotline.ConfigTest do
  # Mutates global Application and OS env.
  use ExUnit.Case, async: false

  alias Hotline.Config

  @app_keys [:token, :base_url]
  @env_vars ["HOTLINE_TOKEN", "HOTLINE_BASE_URL"]

  setup do
    app_snapshot = for key <- @app_keys, do: {key, Application.fetch_env(:hotline, key)}
    env_snapshot = for var <- @env_vars, do: {var, System.get_env(var)}

    Enum.each(@app_keys, &Application.delete_env(:hotline, &1))
    Enum.each(@env_vars, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(app_snapshot, fn
        {key, {:ok, value}} -> Application.put_env(:hotline, key, value)
        {key, :error} -> Application.delete_env(:hotline, key)
      end)

      Enum.each(env_snapshot, fn
        {var, nil} -> System.delete_env(var)
        {var, value} -> System.put_env(var, value)
      end)
    end)
  end

  describe "resolve/2" do
    test "opts take highest priority" do
      Application.put_env(:hotline, :token, "app-token")
      System.put_env("HOTLINE_TOKEN", "env-token")

      assert Config.resolve(:token, token: "opt-token") == "opt-token"
    end

    test "app env is second priority" do
      Application.put_env(:hotline, :token, "app-token")
      System.put_env("HOTLINE_TOKEN", "env-token")

      assert Config.resolve(:token) == "app-token"
    end

    test "system env is third priority" do
      System.put_env("HOTLINE_TOKEN", "env-token")

      assert Config.resolve(:token) == "env-token"
    end

    test "returns default when nothing set" do
      assert Config.resolve(:base_url) == "https://api.telegram.org"
    end

    test "returns nil for unknown keys with no default" do
      assert Config.resolve(:nonexistent) == nil
    end
  end

  describe "token!/1" do
    test "returns token when configured" do
      assert Config.token!(token: "my-token") == "my-token"
    end

    test "raises when not configured" do
      assert_raise RuntimeError, ~r/bot token not configured/, fn ->
        Config.token!()
      end
    end

    test "trims surrounding whitespace" do
      assert Config.token!(token: "  my-token\n") == "my-token"

      System.put_env("HOTLINE_TOKEN", "env-token\n")
      assert Config.token!() == "env-token"
    end

    test "raises on a blank token" do
      assert_raise RuntimeError, ~r/bot token not configured/, fn ->
        Config.token!(token: " \n")
      end
    end
  end

  describe "base_url/1" do
    test "returns default base_url" do
      assert Config.base_url() == "https://api.telegram.org"
    end

    test "returns custom base_url from opts" do
      assert Config.base_url(base_url: "http://localhost:8081") == "http://localhost:8081"
    end
  end
end
