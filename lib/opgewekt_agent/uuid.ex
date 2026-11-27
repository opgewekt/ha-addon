defmodule OpgewektAgent.UUID do
  @moduledoc "Random (version 4) UUIDs, for batch and event ids."

  @doc """
  A new random UUID.

      iex> OpgewektAgent.UUID.generate() =~ ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
      true
  """
  @spec generate() :: String.t()
  def generate do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    <<a::48, 4::4, b::12, 2::2, c::62>> |> Base.encode16(case: :lower) |> format()
  end

  defp format(<<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>>),
    do: Enum.join([a, b, c, d, e], "-")
end
