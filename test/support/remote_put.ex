defmodule MigSVtree.Test.RemotePut do
  @moduledoc """
  Opens its own, independent Zenoh session (distinct from the singleton
  `MigSVtree.Handoff` session) so tests can simulate a genuinely remote put —
  as opposed to going through the same `MigSVtree.Handoff` instance, which is
  filtered out by `allowed_origin: :remote` on the subscribe side (see
  `lib/migsvtree/handoff.ex`). Mirrors `Handoff`'s exact key/payload wire
  format so it round-trips with `Handoff.get_term/1`, `await_term/2`, etc.
  """

  def term(key, value) do
    with_session(fn session ->
      payload = :erlang.term_to_binary(%{key: key, value: value})
      Zenohex.Session.put(session, "Elixir.MigSVtree.Handoff/term/#{key}", payload)
    end)
  end

  def modules_and_term(key, modules, term) do
    with_session(fn session ->
      maps =
        Enum.map(modules, fn module ->
          {^module, binary, filename} = :code.get_object_code(module)

          %{
            module: module,
            binary: binary,
            filename: filename,
            version: apply(module, :__info__, [:md5]),
            hash: :crypto.hash(:sha256, binary)
          }
        end)

      payload = :erlang.term_to_binary(%{modules: maps, term: term})
      Zenohex.Session.put(session, "Elixir.MigSVtree.Handoff/bundle/#{key}", payload)
    end)
  end

  defp with_session(fun) do
    {:ok, session} = Zenohex.Session.open(MigSVtree.ZenohConfig.client_config())
    result = fun.(session)
    Zenohex.Session.close(session)
    result
  end
end
