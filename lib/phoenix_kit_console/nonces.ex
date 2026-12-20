defmodule PhoenixKitConsole.Nonces do
  @moduledoc """
  Single use of a signed request's nonce, across nodes: one insert into
  `phoenix_kit_console_nonces` that conflicts on `(link_key, nonce)`. The envelope's
  timestamp window (±60 s) bounds how long a nonce must be remembered; `prune/0` deletes
  those older than twice the window plus #{div(300, 60)} minutes.
  """

  import Ecto.Query

  alias PhoenixKit.ConsoleAgent.Envelope

  # A nonce is stamped with the claiming node's clock and pruned by another's: the margin
  # keeps a replay window from opening when the console's nodes disagree by a few minutes.
  @clock_margin 300

  @doc "`:ok` the first time `nonce` is seen for `link_key`, `{:error, :replay}` after."
  @spec claim(String.t(), String.t()) :: :ok | {:error, :replay}
  def claim(link_key, nonce) when is_binary(link_key) and is_binary(nonce) do
    if byte_size(nonce) > 64 do
      {:error, :replay}
    else
      {count, _} =
        repo().insert_all(
          "phoenix_kit_console_nonces",
          [%{link_key: link_key, nonce: nonce, inserted_at: now()}],
          on_conflict: :nothing,
          prefix: prefix()
        )

      if count == 1, do: :ok, else: {:error, :replay}
    end
  end

  @doc "Deletes nonces older than twice the clock window plus a margin for node clocks."
  @spec prune() :: non_neg_integer()
  def prune do
    cutoff = NaiveDateTime.add(now(), -(2 * Envelope.skew_seconds() + @clock_margin))

    {count, _} =
      repo().delete_all(
        from(n in "phoenix_kit_console_nonces", where: n.inserted_at < ^cutoff),
        prefix: prefix()
      )

    count
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_naive()

  # The same compile-time prefix `PhoenixKit.SchemaPrefix` gives the schemas.
  @prefix Application.compile_env(:phoenix_kit, :prefix)
  defp prefix, do: @prefix

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
