defmodule Hotline.Stream do
  @moduledoc """
  Lazy stream of Telegram updates for IEx exploration.

  Usage:

      Hotline.stream(token: "your-token")
      |> Enum.each(fn update -> IO.inspect(update) end)

  ## Options

    * `:token`, `:base_url`, `:req_options` - passed to `Hotline.Client.request/3`.
    * `:timeout` - long-poll timeout in seconds (default 30).
    * `:request_fun` - 3-arity function used instead of `Hotline.Client.request/3`.

  An API error with code 401 or 404 (bad token or base URL) raises. Other
  errors are logged and retried after `retry_after` seconds when Telegram
  provides it, otherwise after 1 second.
  """

  require Logger

  alias Hotline.{Client, Error, Types.Update}

  @fatal_codes [401, 404]

  @doc "Create a lazy stream of Telegram updates."
  def resource(opts \\ []) do
    request_fun = opts[:request_fun] || (&Client.request/3)
    req_opts = Keyword.take(opts, [:token, :base_url, :req_options])
    timeout = opts[:timeout] || 30

    Stream.resource(
      fn -> 0 end,
      fn offset ->
        case request_fun.("getUpdates", %{offset: offset, timeout: timeout}, req_opts) do
          {:ok, []} ->
            {[], offset}

          {:ok, updates} when is_list(updates) ->
            parsed = Enum.map(updates, &Update.parse/1)
            {parsed, List.last(parsed).update_id + 1}

          {:error, %Error{type: :api, code: code} = error} when code in @fatal_codes ->
            raise "Hotline.Stream: getUpdates failed, check the bot token and base_url: " <>
                    Exception.message(error)

          {:error, error} ->
            Logger.warning("Hotline.Stream: getUpdates failed: #{format_error(error)}")
            Process.sleep(retry_delay_ms(error))
            {[], offset}
        end
      end,
      fn _offset -> :ok end
    )
  end

  defp retry_delay_ms(%Error{} = error) do
    case Error.retry_after(error) do
      seconds when is_integer(seconds) -> seconds * 1000
      nil -> 1_000
    end
  end

  defp retry_delay_ms(_error), do: 1_000

  defp format_error(error) when is_exception(error), do: Exception.message(error)
  defp format_error(error), do: inspect(error)
end
