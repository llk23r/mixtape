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
    Kernel =>
      {:except,
       ~w(apply spawn spawn_link spawn_monitor send self make_ref node binding dbg struct struct! function_exported? macro_exported? exit)a},
    Enum => {:except, ~w(random shuffle take_random)a},
    Stream => {:except, ~w(interval timer)a},
    # Atoms from data: new ones are never freed, and existing ones name any module.
    String => {:except, ~w(to_atom to_existing_atom)a},
    List => {:except, ~w(to_atom to_existing_atom)a},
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
    # version: differs between machines, and a copy must compute what the original did.
    Regex => {:except, ~w(version)a},
    # default_port/2 sets it for the whole VM (and /1 reads what it set); decode_query
    # takes a path that writes a warning and global counters.
    URI => {:except, ~w(default_port decode_query)a},
    # Formatting a stack trace reads the working directory and which app holds a module.
    Exception => {:only, ~w(message exception?)a},
    Version => :all,
    # One sets the VM's time zone database; the other writes a warning.
    Calendar =>
      {:except, ~w(put_time_zone_database get_time_zone_database compatible_calendars?)a},
    Calendar.ISO => :all,
    Date => {:except, ~w(utc_today)a},
    Time => {:except, ~w(utc_now)a},
    NaiveDateTime => {:except, ~w(utc_now local_now)a},
    DateTime => {:except, ~w(utc_now now now!)a},
    String.Chars => :all,
    List.Chars => :all,
    Inspect => :all,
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
       ~w(date_to_gregorian_days datetime_to_gregorian_seconds gregorian_days_to_date gregorian_seconds_to_datetime day_of_the_week is_leap_year last_day_of_the_month valid_date rfc3339_to_system_time)a},
    :erlang =>
      {:only,
       ~w(+ - * / div rem abs band bor bxor bnot bsl bsr == /= =:= =/= < > =< >= and or not xor ++ --
          is_atom is_binary is_bitstring is_boolean is_float is_function is_integer is_list is_map is_number is_tuple is_map_key is_record
          element setelement tuple_size size map_size map_get hd tl length byte_size bit_size binary_part split_binary
          make_tuple append_element delete_element insert_element tuple_to_list list_to_tuple
          iolist_to_binary iolist_size list_to_binary binary_to_list bitstring_to_list list_to_bitstring
          atom_to_binary atom_to_list
          integer_to_binary integer_to_list binary_to_integer list_to_integer float_to_binary float_to_list binary_to_float list_to_float
          float round trunc ceil floor max min phash2 crc32 adler32 md5 term_to_binary
          error throw get_module_info)a}
  }

  # Of these, only these arities. error/3 can say which function formats the error,
  # and raise/3 can hand over a stack trace a program made, whose entries can name one:
  # Elixir calls it when the error is formatted. So a program makes no stack trace.
  @arities %{{:erlang, :error} => [1, 2]}

  # What the listed functions use on a program's behalf, that a program may not call
  # itself: a function, or one call from one function (`{caller, callee}`). Each only computes, or reads what no program can write. The wall guard
  # follows every listed function through the code of the VM it runs on, down to what
  # the VM does natively, and fails on anything that is neither listed nor here.
  @trusted %{
    {:erts_internal, :map_next, 3} => "walks a map",
    {:erts_internal, :cmp_term, 2} => "compares two terms",
    {:erts_internal, :list_to_integer, 2} => "parses an integer",
    {:erlang, :phash, 2} => "hashes a term",
    {:erlang, :is_reference, 1} => "a type check",
    {:erlang, :is_pid, 1} => "a type check",
    {:erlang, :is_port, 1} => "a type check",
    {:erlang, :member, 2} => "looks in a list",
    {:erlang, :convert_time_unit, 3} => "arithmetic on a number given",
    {:erlang, :apply, 2} =>
      "calls a function value, which is a program's own or one checked where it was made",
    {:erlang, :fun_info, 2} => "the arity of a function the program gave",
    {:re, :compile, 1} => "compiles a regular expression",
    {:re, :compile, 2} => "compiles a regular expression",
    {:crypto, :hash_nif, 2} => "the native hash",
    {:crypto, :hash_init_nif, 1} => "the native hash",
    {:crypto, :hash_update_nif, 2} => "the native hash",
    {:crypto, :hash_final_nif, 1} => "the native hash",
    {:crypto, :mac_nif, 4} => "the native MAC",
    {{:maps, :fold, 3}, {:erlang, :make_ref, 0}} =>
      "tags its own errors with a fresh reference, which it never returns",
    {{:maps, :map, 2}, {:erlang, :make_ref, 0}} =>
      "tags its own errors with a fresh reference, which it never returns",
    {{:maps, :filter, 2}, {:erlang, :make_ref, 0}} =>
      "tags its own errors with a fresh reference, which it never returns",
    {{:maps, :foreach, 2}, {:erlang, :make_ref, 0}} =>
      "tags its own errors with a fresh reference, which it never returns",
    {{:maps, :filtermap, 2}, {:erlang, :make_ref, 0}} =>
      "tags its own errors with a fresh reference, which it never returns",
    {{Enum, :group_by, 3}, {:erlang, :binary_to_atom, 1}} => "makes the atom Dict, a constant",
    {{Exception, :format_application, 1}, {:application, :get_application, 1}} =>
      "names the app a module is in, when an inspect fails; the same on every machine with the same Elixir",
    {{Exception, :format_application, 1}, {:application, :get_key, 2}} =>
      "names the app a module is in, when an inspect fails; the same on every machine with the same Elixir",
    {Code.Identifier, :extract_anonymous_fun_parent, 1} =>
      "makes an atom from part of an atom's name; a program has only the atoms in its text, so it can make no more than that",
    {IO, :warn, 1} =>
      "writes a deprecation warning to the system's log, with where it was; nothing a program can read",
    {IO, :warn, 2} =>
      "writes a deprecation warning to the system's log; nothing a program can read",
    {IO, :warn_once, 3} =>
      "writes a deprecation warning to the system's log, once; nothing a program can read",
    {:re, :run, 2} => "runs a regular expression",
    {:re, :run, 3} => "runs a regular expression",
    {:erlang, :error, 3} =>
      "the standard library raising its own errors, which name its own formatter",
    {:erlang, :raise, 3} =>
      "the standard library raising again an error it caught, with its real stack trace",
    {:erlang, :function_exported, 3} =>
      "says whether a module has a function, to suggest a name in an error",
    {{Inspect.Algebra, :to_doc, 2}, {Process, :get, 1}} =>
      "keeps how deep an inspect is, in the step's own process",
    {{Inspect.Algebra, :to_doc, 2}, {Process, :put, 2}} =>
      "keeps how deep an inspect is, in the step's own process",
    {{Inspect.Algebra, :to_doc, 2}, {Process, :delete, 1}} =>
      "keeps how deep an inspect is, in the step's own process",
    {{:io_lib, :write1, 4}, {:erlang, :fun_to_list, 1}} => "writes a value as text",
    {{:io_lib, :write1, 4}, {:erlang, :pid_to_list, 1}} => "writes a value as text",
    {{:io_lib, :write1, 4}, {:erlang, :port_to_list, 1}} => "writes a value as text",
    {{:io_lib, :write1, 4}, {:erlang, :ref_to_list, 1}} => "writes a value as text",
    {{Code.Normalizer, :maybe_escape_literal, 2}, {:erlang, :binary_to_atom, 1}} =>
      "escapes an atom's name; a program has only the atoms in its text, so it can make no more than that",
    {:io, :printable_range, 0} => "the VM's +pc flag, fixed when it starts",
    {:erl_features, :keywords, 0} =>
      "Erlang's keywords, worked out once per VM from how it was started",
    {:erl_features, :info, 1} =>
      "Erlang's language features, worked out once per VM from how it was started",
    {:elixir_config, :identifier_tokenizer, 0} => "which tokenizer Elixir uses",
    {:code, :ensure_modules_loaded, 1} =>
      "loads modules from Erlang's own code path to print a value, as a call to a module not loaded yet does",
    {{:io_lib, :write_bin1, 6}, {:erlang, :fun_to_list, 1}} => "writes a value as text",
    {{:io_lib, :write_bin1, 6}, {:erlang, :pid_to_list, 1}} => "writes a value as text",
    {{:io_lib, :write_bin1, 6}, {:erlang, :port_to_list, 1}} => "writes a value as text",
    {{:io_lib, :write_bin1, 6}, {:erlang, :ref_to_list, 1}} => "writes a value as text",
    {{Code.Normalizer, :normalize_literal, 3}, {:erlang, :binary_to_atom, 1}} =>
      "escapes an atom's name; a program has only the atoms in its text, so it can make no more than that",
    {:elixir_config, :is_bootstrap, 0} => "whether Elixir is building itself",
    {Calendar, :get_time_zone_database, 0} =>
      "reads which time zone database Elixir was set up with; nothing on the list sets it",
    {{Code.Formatter, :maybe_sigil_to_algebra, 4}, {:erlang, :binary_to_atom, 1}} =>
      "names a sigil from an atom's name; a program has only the atoms in its text, so it can make no more than that",
    {{Enum, :aggregate, 3}, {:erlang, :make_ref, 0}} =>
      "marks an empty list with a fresh reference, which it never returns",
    {Inspect.Opts, :default_inspect_fun, 0} =>
      "reads how values are inspected; what sets it is off the list",
    {ErlangError, :error_info, 3} =>
      "calls the function a stack trace's error_info names, when Elixir formats an error; a program cannot make a stack trace (error/3 and raise/3 are off the list) and nothing on the list takes one",
    {Exception, :format_stacktrace, 1} =>
      "formats the program's own stack when an inspect fails, with Elixir's file names",
    {:re, :inspect, 2} => "names in a compiled regular expression",
    {Regex, :version, 0} => "stamps a compiled expression with this VM's PCRE version",
    {:elixir_config, :get, 2} => "reads Elixir's settings, which nothing on the list writes",
    {:elixir_erl_pass, :no_parens_remote, 2} =>
      "Elixir's own x.y on values its own code made; a program's x.y is Map.fetch!, and the Inspect.Algebra functions that take what a program gives are off the list"
  }

  @doc "What the listed functions may use on a program's behalf, with why: `{module, fun, arity} => why`."
  def trusted, do: @trusted

  @doc "The list, `module => :all | {:only, funs} | {:except, funs}`."
  def listed, do: @allowed

  # What any module a program may name can be asked: these build or describe an
  # exception or a struct.
  @any ~w(exception message __struct__)a

  # Kernel's own forms that change what the module is, or run something while it is compiled.
  @forms ~w(defmodule defimpl defprotocol defoverridable import require use alias receive super quote unquote unquote_splicing)a
  @attributes ~w(doc moduledoc spec type typep opaque typedoc impl)a
  # Opcodes that reach another process or call what is named only at run time.
  @ops ~w(apply apply_last send loop_rec loop_rec_end wait wait_timeout timeout recv_marker_bind recv_marker_clear recv_marker_reserve recv_marker_use)a

  @doc """
  May a program name `module`, as a call, a struct or an atom? The listed modules and
  Elixir's own exceptions. The standard library calls functions by name on a module
  it finds in data (an exception's `message/1`, a struct's `fetch/2`, a sorter's
  `compare/2`), so a module a program could name is a module it could reach. The wall
  guard follows exactly these.
  """
  def nameable?(module),
    do: Map.has_key?(@allowed, module) or MapSet.member?(exceptions(), module)

  # The exceptions a program may name: those it meets when it computes. Others (a
  # file's, a compiler's) format their message by asking modules named in their data.
  @exceptions [
    ArgumentError,
    ArithmeticError,
    BadArityError,
    BadBooleanError,
    BadFunctionError,
    BadMapError,
    BadStructError,
    CaseClauseError,
    CondClauseError,
    Enum.EmptyError,
    Enum.OutOfBoundsError,
    FunctionClauseError,
    JSON.DecodeError,
    KeyError,
    MatchError,
    Protocol.UndefinedError,
    Regex.CompileError,
    RuntimeError,
    SystemLimitError,
    TryClauseError,
    UndefinedFunctionError,
    URI.Error,
    Version.InvalidRequirementError,
    Version.InvalidVersionError,
    WithClauseError
  ]

  defp exceptions, do: MapSet.new(@exceptions)

  @doc "May `module.fun` (of `arity`, when known) be called from a program that computes?"
  def allowed?(module, fun, arity \\ nil) do
    (fun in @any and nameable?(module)) or
      (case @arities[{module, fun}] do
         nil -> true
         arities -> arity == nil or arity in arities
       end and listed?(module, fun))
  end

  defp listed?(module, fun) do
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
      {:error, {meta, msg, token}} ->
        {:error, "line #{meta[:line]}: #{inspect(msg) |> String.trim("\"")}#{token}"}

      refused when is_list(refused) ->
        {:error, say(refused)}
    end
  end

  @doc "Compile a program read by `read/1` as `module`, within bounds. `{:ok, binary}` or `{:error, why}`."
  def compile(module, quoted, file, wrap \\ & &1) do
    me = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:max_heap_size, %{
          size: div(256 * 1024 * 1024, :erlang.system_info(:wordsize)),
          kill: true,
          error_logger: false
        })

        result =
          try do
            {result, _diagnostics} =
              Code.with_diagnostics(fn ->
                Code.compile_quoted({:defmodule, [], [module, [do: wrap.(quoted)]]}, file)
              end)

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
          [] ->
            {:ok, binary}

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

    ops =
      for {:function, _, _, _, body} <- code,
          i <- body,
          op = if(is_tuple(i), do: elem(i, 0), else: i),
          op in @ops,
          uniq: true,
          do: op

    funs =
      for {:function, _, _, _, body} <- code,
          i <- body,
          f <- literal_funs(i),
          {:type, :external} == Function.info(f, :type) do
        info = Function.info(f)
        {info[:module], info[:name], info[:arity]}
      end

    calls =
      for {m, f, a} <- imports ++ funs,
          m != own,
          not allowed?(m, f, a),
          uniq: true,
          do: "#{name(m)}.#{f}/#{a}"

    {:ok, {_, [atoms: table]}} = :beam_lib.chunks(binary, [:atoms])

    names =
      for a <- Enum.map(table, &elem(&1, 1)) ++ atoms_in(code),
          a != own,
          elixir_module?(a),
          not nameable?(a),
          uniq: true,
          do: name(a)

    calls ++ names ++ Enum.map(ops, &"#{&1} (an instruction)")
  end

  # Every atom in the code, those inside literals included.
  defp atoms_in(term) when is_atom(term), do: [term]

  defp atoms_in(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.flat_map(&atoms_in/1)

  defp atoms_in(term) when is_list(term), do: Enum.flat_map(term, &atoms_in/1)
  defp atoms_in(%{} = term), do: term |> Map.to_list() |> atoms_in()
  defp atoms_in(_), do: []

  defp literal_funs(term) when is_function(term), do: [term]

  defp literal_funs(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.flat_map(&literal_funs/1)

  defp literal_funs(term) when is_list(term), do: Enum.flat_map(term, &literal_funs/1)
  defp literal_funs(_), do: []

  # ------------------------------------------------------------------- the text

  defp refused(ast) do
    {_, found} = Macro.prewalk(ast, [], fn node, acc -> {node, check(node) ++ acc} end)
    found |> Enum.reverse() |> Enum.uniq()
  end

  # A remote call: the module must be named in the text, and the call allowed.
  defp check({{:., _, [left, fun]}, meta, args}) when is_atom(fun) do
    case module_of(left) do
      {:ok, :own} ->
        []

      {:ok, mod} ->
        if allowed?(mod, fun, if(is_list(args), do: length(args))),
          do: [],
          else: ["#{name(mod)}.#{fun}"]

      :none ->
        if meta[:no_parens], do: [], else: ["a call on a module named only at run time (.#{fun})"]
    end
  end

  defp check({:@, _, [{name, _, _}]}) when is_atom(name) do
    if name in @attributes or not Map.has_key?(Module.reserved_attributes(), name),
      do: [],
      else: ["@#{name}"]
  end

  defp check({form, _, args}) when form in @forms and is_list(args), do: [to_string(form)]

  # A call to one of Kernel's functions, or to the program's own.
  defp check({fun, meta, args}) when is_atom(fun) and is_list(args) do
    _ = meta

    if allowed?(Kernel, fun) or not function_exported?(Kernel, fun, length(args)),
      do: [],
      else: ["#{fun}"]
  end

  # A module named as a value, or an atom that is a module's name.
  defp check({:__aliases__, _, parts}) do
    case module_of({:__aliases__, [], parts}) do
      {:ok, mod} -> if nameable?(mod), do: [], else: ["#{name(mod)}"]
      :none -> []
    end
  end

  defp check(atom) when is_atom(atom) do
    if elixir_module?(atom) and not nameable?(atom), do: [name(atom)], else: []
  end

  defp check(_), do: []

  defp elixir_module?(atom), do: String.starts_with?(Atom.to_string(atom), "Elixir.")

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
