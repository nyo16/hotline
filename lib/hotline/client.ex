defmodule Hotline.Client do
  @moduledoc """
  HTTP client for the Telegram Bot API using Req.

  Handles JSON and multipart requests, telemetry, and response parsing.
  Top-level `nil` params are dropped before encoding.

  ## Options

    * `:token` - bot token (see `Hotline.Config.token!/1`).
    * `:base_url` - API base URL (see `Hotline.Config.base_url/1`).
    * `:req_options` - keyword list merged last into the Req call, so it
      overrides any option set here (for example `plug:` in tests).

  ## Retries and timeouts

  Only `Req.TransportError` with reason `:econnrefused` is retried (up to 3
  times), because the request never reached Telegram. Timeouts, closed
  connections, 429 and 5xx responses are returned as errors and never retried
  client-side, so non-idempotent calls such as `sendMessage` are not
  duplicated. Redirects are not followed.

  `getUpdates` gets `receive_timeout` set to the long-poll `timeout` param
  (in seconds) plus 10 seconds.

  ## Token handling

  The bot token is embedded in the request path (`/bot<TOKEN>/<method>`) as the
  Telegram API requires. The token is replaced with `[REDACTED]` in every
  `Hotline.Error` message returned by this module, and telemetry metadata does
  not carry the URL.

  ## Telemetry

    * `[:hotline, :request, :start]` - metadata `%{method, params}`.
    * `[:hotline, :request, :stop]` - measurements `%{duration}`, metadata
      `%{method, params, result: :ok | :error, error: Hotline.Error.t() | nil}`.

  `params` in metadata are the request params with file payloads replaced by
  `{:file, filename}` / `{:file_content, filename}`. They still contain message
  text and chat ids, so handlers should avoid logging them verbatim.
  """

  alias Hotline.{Config, Error}

  @max_retries 3
  @long_poll_grace_ms 10_000

  @doc "Make a request to the Telegram Bot API."
  def request(method, params \\ %{}, opts \\ []) do
    token = Config.token!(opts)
    base_url = Config.base_url(opts)
    url = "#{base_url}/bot#{token}/#{method}"
    params = normalize_params(params)
    {file_params, json_params} = split_params(params)

    metadata = %{method: method, params: telemetry_params(params)}

    :telemetry.execute(
      [:hotline, :request, :start],
      %{system_time: System.system_time()},
      metadata
    )

    start_time = System.monotonic_time()

    body_opts =
      if map_size(file_params) > 0 do
        [form_multipart: multipart_fields(json_params, file_params)]
      else
        [body: JSON.encode!(json_params), headers: [{"content-type", "application/json"}]]
      end

    req_opts =
      [
        decode_body: false,
        retry: &retry?/2,
        max_retries: @max_retries,
        redirect: false
      ]
      |> put_receive_timeout(method, params)
      |> Keyword.merge(body_opts)
      |> Keyword.merge(opts[:req_options] || [])

    result = url |> Req.post(req_opts) |> handle_response(token)

    duration = System.monotonic_time() - start_time

    stop_metadata =
      case result do
        {:ok, _} -> Map.merge(metadata, %{result: :ok, error: nil})
        {:error, error} -> Map.merge(metadata, %{result: :error, error: error})
      end

    :telemetry.execute([:hotline, :request, :stop], %{duration: duration}, stop_metadata)

    result
  end

  # Only retry when the connection was refused: the request was never sent, so
  # retrying cannot duplicate a non-idempotent call.
  defp retry?(_request, %Req.TransportError{reason: :econnrefused}), do: true
  defp retry?(_request, _response_or_exception), do: false

  defp put_receive_timeout(req_opts, "getUpdates", params) do
    timeout_s = Map.get(params, :timeout) || Map.get(params, "timeout") || 0
    Keyword.put(req_opts, :receive_timeout, to_integer(timeout_s) * 1000 + @long_poll_grace_ms)
  end

  defp put_receive_timeout(req_opts, _method, _params), do: req_opts

  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(value) when is_binary(value), do: String.to_integer(value)

  defp multipart_fields(json_params, file_params) do
    form_fields =
      Enum.map(json_params, fn {k, v} ->
        {to_string(k), encode_param_value(v)}
      end)

    file_fields =
      Enum.map(file_params, fn {k, v} ->
        {to_string(k), build_file_part(v)}
      end)

    form_fields ++ file_fields
  end

  defp build_file_part({:file, path}) do
    filename = Path.basename(path)
    {File.read!(path), filename: filename, content_type: MIME.from_path(filename)}
  end

  defp build_file_part({:file_content, data, filename}) do
    {data, filename: filename, content_type: MIME.from_path(filename)}
  end

  defp handle_response({:ok, %Req.Response{status: status, body: body}}, token) do
    case decode_body(body) do
      {:ok, %{"ok" => true, "result" => result}} ->
        {:ok, result}

      {:ok, %{"ok" => false, "error_code" => code, "description" => desc} = resp} ->
        {:error, Error.api(code, redact(desc, token), resp["parameters"])}

      {:ok, _} ->
        {:error, Error.transport("unexpected response format (HTTP #{status})")}

      :error ->
        {:error, Error.transport("invalid JSON response (HTTP #{status})")}
    end
  end

  defp handle_response({:error, %Req.TransportError{reason: reason}}, token) do
    {:error, Error.transport(redact("transport error: #{inspect(reason)}", token))}
  end

  defp handle_response({:error, exception}, token) when is_exception(exception) do
    {:error, Error.transport(redact(Exception.message(exception), token))}
  end

  defp handle_response({:error, reason}, token) do
    {:error, Error.transport(redact("request failed: #{inspect(reason)}", token))}
  end

  defp redact(message, token) when is_binary(message),
    do: String.replace(message, token, "[REDACTED]")

  defp decode_body(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _} -> :error
    end
  end

  defp decode_body(body) when is_map(body), do: {:ok, body}

  defp normalize_params(params) do
    for {k, v} <- params, v != nil, into: %{}, do: {k, v}
  end

  defp split_params(params) do
    {file, json} =
      Enum.split_with(params, fn
        {_k, {:file, _}} -> true
        {_k, {:file_content, _, _}} -> true
        _ -> false
      end)

    {Map.new(file), Map.new(json)}
  end

  defp telemetry_params(params) do
    Map.new(params, fn
      {k, {:file, path}} -> {k, {:file, Path.basename(path)}}
      {k, {:file_content, _data, filename}} -> {k, {:file_content, filename}}
      other -> other
    end)
  end

  defp encode_param_value(v) when is_map(v), do: JSON.encode!(v)
  defp encode_param_value(v) when is_list(v), do: JSON.encode!(v)
  defp encode_param_value(v), do: to_string(v)
end
