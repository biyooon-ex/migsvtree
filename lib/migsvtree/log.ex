defmodule MigSVtree.Log do
  @moduledoc false
  # Logs through Erlang's `:logger`, which both the BEAM and AtomVM have
  # (design decision 11). Elixir's `Logger` is not available on AtomVM.
  #
  # On the BEAM, `:logger` feeds Elixir's Logger and its backends (RingLogger on
  # Nerves). On AtomVM, estdlib's `logger` drops messages unless
  # `logger_manager` has been started by the application, and its default
  # level is `notice`.
  #
  # The format is a charlist with `~ts` / `~p`, as `:io_lib.format/2` takes.

  def info(format, args), do: :logger.info(format, args, %{domain: [:migsvtree]})
  def notice(format, args), do: :logger.notice(format, args, %{domain: [:migsvtree]})
  def warning(format, args), do: :logger.warning(format, args, %{domain: [:migsvtree]})
end
