defmodule Mixtape.Pure do
  @moduledoc """
  The wall around a program that computes.

  Such a program runs inside the system, so what it can call is what anyone who can
  store a program can do here. It may compute and nothing else: it can call what is
  on the list below and its own functions, and that is all. The list is of things
  that only compute; nothing on it reaches a file, a process, the clock or the VM.

  Twice, because compiling runs code (a module's body, its attributes, the macros
  it uses): the text is read first, and nothing it does not allow is ever compiled;
  then what the compiler made is read, call by call, against the same list.
  A compile is bounded in time and memory, since a program can also loop there.
  """

  # Module => :all, or only these functions, or all but these.
  @allowed %{
    Kernel => {:except, ~w(apply spawn spawn_link spawn_monitor send self make_ref node binding dbg struct struct! function_exported? macro_exported? exit)a},
    Enum => {:except, ~w(random shuffle take_random)a},
    Stream => {:except, ~w(interval timer)a},
    String => {:except, ~w(to_atom)a},
    List => :all,
    Map => :all,
    MapSet => :all,
    Keyword => :all,
    Tuple => :all,
    Integer => :all,
    Float => :all,
    Range => :all,
    Access => :all,
    Base => :all,
    Bitwise => :all,
    JSON => :all,
    Regex => :all,
    URI => :all,
    Exception => :all,
    Version => :all,
    Calendar => :all,
    Calendar.ISO => :all,
    Date => {:except, ~w(utc_today)a},
    Time => {:except, ~w(utc_now)a},
    NaiveDateTime => {:except, ~w(utc_now local_now)a},
    DateTime => {:except, ~w(utc_now now now!)a},
    String.Chars => :all,
    List.Chars => :all,
    Inspect => :all,
    Inspect.Algebra => :all,
    Inspect.Opts => :all,
    Enumerable => :all,
    Collectable => :all,
    :lists => :all,
    :maps => :all,
    :binary => :all,
    :math => :all,
    :unicode => :all,
    :string => :all,
    :proplists => :all,
    :orddict => :all,
    :ordsets => :all,
    :gb_trees => :all,
    :gb_sets => :all,
    :queue => :all,
    :sets => :all,
    :array => :all,
    :base64 => :all,
    # Waits, in the step's own process, under its time limit.
    :timer => {:only, ~w(sleep)a},
    Process => {:only, ~w(sleep)a},
    Function => {:only, ~w(identity)a},
    :crypto => {:only, ~w(hash hash_init hash_update hash_final mac)a},
    :calendar =>
      {:only,
       ~w(date_to_gregorian_days datetime_to_gregorian_seconds gregorian_days_to_date gregorian_seconds_to_datetime day_of_the_week is_leap_year last_day_of_the_month valid_date iso_week_number rfc3339_to_system_time system_time_to_rfc3339)a},
    :erlang =>
      {:only,
       ~w(+ - * / div rem abs band bor bxor bnot bsl bsr == /= =:= =/= < > =< >= and or not xor ++ --
          is_atom is_binary is_bitstring is_boolean is_float is_function is_integer is_list is_map is_number is_tuple is_map_key is_record
          element setelement tuple_size size map_size map_get hd tl length byte_size bit_size binary_part split_binary
          make_tuple append_element delete_element insert_element tuple_to_list list_to_tuple
          iolist_to_binary iolist_size list_to_binary binary_to_list bitstring_to_list list_to_bitstring
          atom_to_binary atom_to_list binary_to_existing_atom list_to_existing_atom
          integer_to_binary integer_to_list binary_to_integer list_to_integer float_to_binary float_to_list binary_to_float list_to_float
          float round trunc ceil floor max min phash2 crc32 adler32 md5 term_to_binary
          error throw raise get_module_info)a}
  }

  # What any module may be asked: these only build or describe an exception or a struct.
  @any ~w(exception message __struct__)a

  # Kernel's own forms that change what the module is, or run something while it is compiled.
  @forms ~w(defmodule defimpl defprotocol defoverridable import require use alias receive super quote unquote unquote_splicing)a
  @attributes ~w(doc moduledoc spec type typep opaque typedoc impl)a
  # Opcodes that reach another process or call what is named only at run time.
  @ops ~w(apply apply_last send loop_rec loop_rec_end wait wait_timeout timeout recv_marker_bind recv_marker_clear recv_marker_reserve recv_marker_use)a

  @doc "May `module.fun` be called from a program that computes?"
  def allowed?(module, fun) do
    fun in @any or
      case @allowed[module] do
        :all -> true
        {:only, funs} -> fun in funs
        {:except, funs} -> fun not in funs
        nil -> false
      end
  end

  @doc """
  Read a program's text: `{:ok, quoted}` ready to compile, or `{:error, why}`.
  `map.key` becomes `Map.fetch!(map, :key)`: without that a name could stand for
  a module there, and the call be made at run time.
  """
  def read(source) do
    with {:ok, ast} <- Code.string_to_quoted(source, columns: false),
         [] <- refused(ast) do
      {:ok, fields(ast)}
    else
      {:error, {meta, msg, token}} -> {:error, "line #{meta[:line]}: #{inspect(msg) |> String.trim("\"")}#{token}"}
      refused when is_list(refused) -> {:error, say(refused)}
    end
  end

  @doc "Compile a program read by `read/1` as `module`, within bounds. `{:ok, binary}` or `{:error, why}`."
  def compile(module, quoted, file, wrap \\ & &1) do
    me = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:max_heap_size, %{size: div(256 * 1024 * 1024, :erlang.system_info(:wordsize)), kill: true, error_logger: false})

        result =
          try do
            {result, _diagnostics} = Code.with_diagnostics(fn -> Code.compile_quoted({:defmodule, [], [module, [do: wrap.(quoted)]]}, file) end)
            {:ok, result}
          rescue
            e -> {:error, Exception.message(e)}
          end

        send(me, {self(), result})
      end)

    receive do
      {^pid, {:ok, [{^module, binary} | _]}} ->
        Process.demonitor(ref, [:flush])

        case called(binary) do
          [] -> {:ok, binary}
          calls ->
            unload(module)
            {:error, say(calls)}
        end

      {^pid, {:error, why}} ->
        Process.demonitor(ref, [:flush])
        unload(module)
        {:error, why}

      {:DOWN, ^ref, _, _, why} ->
        unload(module)
        {:error, "compiling it went past 256 MB (#{inspect(why)})"}
    after
      10_000 ->
        Process.exit(pid, :kill)
        unload(module)
        {:error, "compiling it took more than 10 seconds"}
    end
  end

  defp unload(module) do
    :code.purge(module)
    :code.delete(module)
  end

  @doc "What a compiled program calls that it may not, as \"Module.fun/arity\"."
  def called(binary) do
    {:ok, {_, [imports: imports]}} = :beam_lib.chunks(binary, [:imports])
    {:beam_file, own, _, _, _, code} = :beam_disasm.file(binary)
    ops = for {:function, _, _, _, body} <- code, i <- body, op = if(is_tuple(i), do: elem(i, 0), else: i), op in @ops, uniq: true, do: op

    funs =
      for {:function, _, _, _, body} <- code, i <- body, f <- literal_funs(i), {:type, :external} == Function.info(f, :type) do
        info = Function.info(f)
        {info[:module], info[:name], info[:arity]}
      end

    calls = for {m, f, a} <- imports ++ funs, m != own, not allowed?(m, f), uniq: true, do: "#{name(m)}.#{f}/#{a}"
    calls ++ Enum.map(ops, &"#{&1} (an instruction)")
  end

  defp literal_funs(term) when is_function(term), do: [term]
  defp literal_funs(term) when is_tuple(term), do: term |> Tuple.to_list() |> Enum.flat_map(&literal_funs/1)
  defp literal_funs(term) when is_list(term), do: Enum.flat_map(term, &literal_funs/1)
  defp literal_funs(_), do: []

  # ------------------------------------------------------------------- the text

  defp refused(ast) do
    {_, found} = Macro.prewalk(ast, [], fn node, acc -> {node, check(node) ++ acc} end)
    found |> Enum.reverse() |> Enum.uniq()
  end

  # A remote call: the module must be named in the text, and the call allowed.
  defp check({{:., _, [left, fun]}, meta, _}) when is_atom(fun) do
    case module_of(left) do
      {:ok, :own} -> []
      {:ok, mod} -> if allowed?(mod, fun), do: [], else: ["#{name(mod)}.#{fun}"]
      :none -> if meta[:no_parens], do: [], else: ["a call on a module named only at run time (.#{fun})"]
    end
  end

  defp check({:@, _, [{name, _, _}]}) when is_atom(name) do
    if name in @attributes or not Map.has_key?(Module.reserved_attributes(), name), do: [], else: ["@#{name}"]
  end

  defp check({form, _, args}) when form in @forms and is_list(args), do: [to_string(form)]

  # A call to one of Kernel's functions, or to the program's own.
  defp check({fun, meta, args}) when is_atom(fun) and is_list(args) do
    _ = meta
    if allowed?(Kernel, fun) or not function_exported?(Kernel, fun, length(args)), do: [], else: ["#{fun}"]
  end

  defp check(_), do: []

  defp module_of({:__aliases__, _, parts}) do
    if Enum.all?(parts, &is_atom/1), do: {:ok, Module.concat(parts)}, else: :none
  end

  defp module_of({:__MODULE__, _, ctx}) when is_atom(ctx), do: {:ok, :own}
  defp module_of(atom) when is_atom(atom), do: {:ok, atom}
  defp module_of(_), do: :none

  # `map.key` on anything that is not a module named in the text is a field.
  defp fields(ast) do
    Macro.prewalk(ast, fn
      {{:., dot, [left, key]}, meta, []} = node when is_atom(key) ->
        if meta[:no_parens] && module_of(left) == :none,
          do: {{:., dot, [{:__aliases__, [alias: false], [:Map]}, :fetch!]}, meta, [left, key]},
          else: node

      node ->
        node
    end)
  end

  defp name(mod) when is_atom(mod), do: mod |> inspect()

  defp say(calls) do
    "a program that computes may only compute: it uses #{Enum.join(calls, ", ")}. " <>
      "Use ctx.now for the time and ctx.read for a kept file; a program that touches the world, the clock or files is an outside program (#!)."
  end
end
