defmodule Genswarms.Telegram.CallbackNamespace do
  @moduledoc """
  Optional namespace guard for inline-keyboard callback data.

  Format: `<prefix>:<key>:<payload>`. With a namespace configured, callback
  data starting with `<prefix>:` is checked against the expected `key`:
  a match yields the inner payload, a different key is foreign, anything
  else under the prefix is malformed. Data without the prefix (and every
  callback when no namespace is configured) passes through unchanged.
  """

  @type t :: %{prefix: String.t(), key: String.t()} | nil

  @doc "Normalize config (atom or string keys). `nil` = guard off; invalid raises."
  @spec normalize(term()) :: t()
  def normalize(nil), do: nil

  def normalize(%{} = ns) do
    prefix = Map.get(ns, :prefix) || Map.get(ns, "prefix")
    key = Map.get(ns, :key) || Map.get(ns, "key")

    if valid_part?(prefix) and valid_part?(key) do
      %{prefix: prefix, key: key}
    else
      raise ArgumentError,
            "callback_namespace needs non-empty, colon-free prefix and key, got: #{inspect(ns)}"
    end
  end

  def normalize(other),
    do: raise(ArgumentError, "callback_namespace must be a map, got: #{inspect(other)}")

  @doc "Build namespaced callback data for a button."
  @spec wrap(String.t(), map()) :: String.t()
  def wrap(payload, ns) do
    %{prefix: prefix, key: key} = normalize(ns)
    "#{prefix}:#{key}:#{payload}"
  end

  @doc "Classify incoming callback data against the configured namespace."
  @spec classify(term(), term()) :: {:ok, term()} | :foreign | :malformed
  def classify(data, ns) when is_binary(data) and not is_nil(ns) do
    %{prefix: prefix, key: key} = normalize(ns)

    case String.split(data, ":", parts: 3) do
      [^prefix, ^key, payload] -> {:ok, payload}
      [^prefix, other, _payload] when other != "" -> :foreign
      [^prefix, _ | _] -> :malformed
      _ -> {:ok, data}
    end
  end

  def classify(data, _ns), do: {:ok, data}

  defp valid_part?(s), do: is_binary(s) and s != "" and not String.contains?(s, ":")
end
