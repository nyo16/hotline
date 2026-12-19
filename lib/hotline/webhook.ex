defmodule Hotline.Webhook do
  @moduledoc """
  Plug for receiving Telegram webhook POSTs.

  Authenticates the request, parses the update, and broadcasts it on the
  node-local `"hotline:updates"` PubSub topic.

  ## Authentication

  The webhook fails closed. Configure the secret you passed to
  `setWebhook` as `secret_token`:

      config :hotline, webhook_secret: System.fetch_env!("TG_WEBHOOK_SECRET")

  Telegram sends it in the `X-Telegram-Bot-Api-Secret-Token` header. The
  header is checked with a constant-time comparison before the body is read;
  requests without exactly one matching header get `401`.

  If `:webhook_secret` is unset (`nil` or `""`), every request is rejected with
  `401` and an error is logged once per VM. To accept unauthenticated requests
  (e.g. behind a trusted proxy that authenticates for you), opt in explicitly:

      config :hotline, webhook_secret: :disabled

  > #### Access control depends on webhook auth {: .warning}
  >
  > Bot `allow` lists, flows and the chat registry trust `from.id` and
  > `chat.id` from the update body. Anyone who can POST to an unauthenticated
  > webhook can forge them, so `allow` is only as strong as the webhook secret.

  ## Responses

    * `200` - update accepted and broadcast
    * `400` - malformed JSON or a body that is not a Telegram update
    * `401` - missing, duplicated or wrong secret header, or no secret configured
    * `413` - body larger than 1 MB
  """

  use Plug.Router

  require Logger

  alias Hotline.Types.Update

  @secret_header "x-telegram-bot-api-secret-token"
  @unset_logged_key {__MODULE__, :unset_secret_logged}
  @parsers_opts Plug.Parsers.init(parsers: [:json], json_decoder: JSON, length: 1_000_000)

  plug(:match)
  plug(:verify_secret)
  plug(:parse_body)
  plug(:dispatch)

  post "/" do
    case parse_update(conn.body_params) do
      {:ok, update} ->
        :telemetry.execute([:hotline, :update, :received], %{}, %{update_id: update.update_id})

        Phoenix.PubSub.local_broadcast(
          Hotline.PubSub,
          "hotline:updates",
          {:hotline_update, update}
        )

        send_resp(conn, 200, "ok")

      :error ->
        send_resp(conn, 400, "bad request")
    end
  end

  match _ do
    send_resp(conn, 404, "not found")
  end

  defp verify_secret(conn, _opts) do
    case Application.get_env(:hotline, :webhook_secret) do
      :disabled ->
        conn

      secret when is_binary(secret) and secret != "" ->
        if valid_secret_header?(conn, secret), do: conn, else: unauthorized(conn)

      # "" usually means an empty env var (`TG_WEBHOOK_SECRET=`); treat it as unset
      # rather than accepting requests that send an empty header.
      unset when unset in [nil, ""] ->
        log_unset_secret_once()
        unauthorized(conn)
    end
  end

  # Exactly one header, compared in constant time.
  defp valid_secret_header?(conn, secret) do
    case get_req_header(conn, @secret_header) do
      [value] -> Plug.Crypto.secure_compare(value, secret)
      _ -> false
    end
  end

  defp unauthorized(conn) do
    conn
    |> send_resp(401, "unauthorized")
    |> halt()
  end

  defp log_unset_secret_once do
    unless :persistent_term.get(@unset_logged_key, false) do
      :persistent_term.put(@unset_logged_key, true)

      Logger.error(
        "Hotline.Webhook rejected a request because :webhook_secret is not configured. " <>
          "Set `config :hotline, webhook_secret: \"...\"` to the secret_token passed to " <>
          "setWebhook, or `config :hotline, webhook_secret: :disabled` to accept " <>
          "unauthenticated requests."
      )
    end
  end

  defp parse_body(conn, _opts) do
    Plug.Parsers.call(conn, @parsers_opts)
  rescue
    Plug.Parsers.ParseError ->
      conn |> send_resp(400, "bad request") |> halt()

    Plug.Parsers.RequestTooLargeError ->
      conn |> send_resp(413, "request too large") |> halt()
  end

  # `Update.parse/1` pattern-matches nested objects; a non-map where an object
  # is expected (e.g. `"message": 5`) raises FunctionClauseError.
  defp parse_update(params) do
    case Update.parse(params) do
      %Update{update_id: id} = update when is_integer(id) -> {:ok, update}
      %Update{} -> :error
    end
  rescue
    FunctionClauseError -> :error
  end
end

defmodule Hotline.Webhook.Router do
  @moduledoc """
  Standalone router for webhook deployment with Bandit.

  Usage in your supervision tree:

      {Bandit, plug: Hotline.Webhook.Router, port: 4000}

  See `Hotline.Webhook` for authentication setup.
  """

  use Plug.Router

  plug(:match)
  plug(:dispatch)

  forward("/webhook", to: Hotline.Webhook)

  match _ do
    send_resp(conn, 404, "not found")
  end
end
