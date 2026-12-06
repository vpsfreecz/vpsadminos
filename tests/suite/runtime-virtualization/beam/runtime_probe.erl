-module(runtime_probe).
-export([main/0]).

main() ->
    try
        run(),
        erlang:halt(0)
    catch
        Class:Reason:Stack ->
            io:format(standard_error, "BEAM probe ~p:~p~n~p~n", [Class, Reason, Stack]),
            erlang:halt(1)
    end.

run() ->
    Parent = self(),
    Workers = [spawn_monitor(fun() -> worker(Parent, Id) end) || Id <- [0, 1]],
    _ = collect(ready, Workers, []),
    {GCBefore, ReclaimedBefore, _} = erlang:statistics(garbage_collection),
    [Pid ! start || {Pid, _} <- Workers],
    Results = collect(worked, Workers, []),
    {GCAfter, ReclaimedAfter, _} = erlang:statistics(garbage_collection),
    [Pid ! release || {Pid, _} <- Workers],
    wait_down(Workers),
    MaxHeap = erlang:system_info(max_heap_size),
    Data = #{
        runtime => <<"beam">>,
        version => list_to_binary(erlang:system_info(version)),
        otp_release => list_to_binary(erlang:system_info(otp_release)),
        cpu_count => erlang:system_info(schedulers_online),
        schedulers => erlang:system_info(schedulers),
        logical_processors => erlang:system_info(logical_processors),
        logical_processors_online => erlang:system_info(logical_processors_online),
        logical_processors_available => erlang:system_info(logical_processors_available),
        dirty_cpu_schedulers => erlang:system_info(dirty_cpu_schedulers),
        dirty_cpu_schedulers_online => erlang:system_info(dirty_cpu_schedulers_online),
        dirty_io_schedulers => erlang:system_info(dirty_io_schedulers),
        async_threads => erlang:system_info(thread_pool_size),
        word_size => erlang:system_info(wordsize),
        max_heap_size => MaxHeap,
        emulator_memory => maps:from_list(erlang:memory()),
        workers => 2,
        rounds => 32,
        worker_results => lists:sort(fun(A, B) -> maps:get(worker_id, A) < maps:get(worker_id, B) end, Results),
        allocated_bytes => lists:sum([maps:get(allocated_bytes, R) || R <- Results]),
        heap_terms => lists:sum([maps:get(heap_terms, R) || R <- Results]),
        checksum => lists:sum([maps:get(checksum, R) || R <- Results]),
        gc_before => GCBefore,
        gc_after => GCAfter,
        reclaimed_words_before => ReclaimedBefore,
        reclaimed_words_after => ReclaimedAfter,
        normal_worker_exits => 2,
        erl_flags => env("ERL_FLAGS"),
        erl_aflags => env("ERL_AFLAGS"),
        erl_zflags => env("ERL_ZFLAGS"),
        erl_libs => env("ERL_LIBS"),
        completed => true
    },
    io:format("~s~n", [json(Data)]).

worker(Parent, Id) ->
    Parent ! {ready, self(), Id},
    receive start -> ok after 10000 -> error(start_timeout) end,
    {Ring, Checksum} = rounds(Id, 0, [], 0),
    Result = #{
        worker_id => Id,
        allocated_bytes => 32 * 1048576,
        heap_terms => 32 * 8192,
        retained_binary_bytes => lists:sum([byte_size(Bin) || {Bin, _} <- Ring]),
        checksum => Checksum + integer_work(250000, Id + 1, 0),
        process_memory_bytes => info(memory),
        heap_size_words => info(heap_size),
        total_heap_size_words => info(total_heap_size),
        gc_info => maps:from_list(info(garbage_collection)),
        completed => true
    },
    Parent ! {worked, self(), Result},
    % Keep real binaries and process-heap terms live while snapshots are taken.
    receive release -> ok after 10000 -> error(release_timeout) end,
    true = lists:all(fun({Bin, Heap}) -> binary:at(Bin, 0) > 0 andalso length(Heap) =:= 8192 end, Ring).

rounds(_, 32, Ring, Checksum) -> {Ring, Checksum};
rounds(Id, Round, Ring, Checksum) ->
    Value = Id * 32 + Round + 1,
    % binary:copy initializes every page, rather than only reserving virtual RAM.
    Bin = binary:copy(<<Value>>, 1048576),
    Pages = lists:sum([binary:at(Bin, Page * 4096) || Page <- lists:seq(0, 255)]),
    Heap = [I + Round + Id || I <- lists:seq(1, 8192)],
    NextRing = lists:sublist([{Bin, Heap} | Ring], 2),
    rounds(Id, Round + 1, NextRing, Checksum + Pages + lists:sum(Heap)).

integer_work(0, _, Sum) -> Sum;
integer_work(I, Weight, Sum) -> integer_work(I - 1, Weight, Sum + I * Weight).

collect(_, [], Results) -> Results;
collect(Tag, Pending, Results) ->
    receive
        {Tag, Pid, Result} ->
            {value, {Pid, _}, Rest} = lists:keytake(Pid, 1, Pending),
            collect(Tag, Rest, [Result | Results]);
        {'DOWN', _, process, Pid, Reason} -> error({early_worker_exit, Pid, Reason})
    after 10000 -> error({worker_timeout, Tag})
    end.

wait_down([]) -> ok;
wait_down(Pending) ->
    receive
        {'DOWN', Ref, process, Pid, normal} ->
            {value, {Pid, Ref}, Rest} = lists:keytake(Pid, 1, Pending),
            wait_down(Rest);
        {'DOWN', _, process, Pid, Reason} -> error({worker_exit, Pid, Reason})
    after 10000 -> error(worker_exit_timeout)
    end.

info(Key) ->
    {Key, Value} = erlang:process_info(self(), Key),
    Value.

env(Name) ->
    case os:getenv(Name) of false -> <<>>; Value -> list_to_binary(Value) end.

% A tiny encoder for this probe's fixed numeric/boolean/string observations.
% OTP 25 has no stdlib json module, and a dependency would obscure the test.
json(Map) when is_map(Map) ->
    Pairs = [[json(atom_to_binary(K, utf8)), $:, json(V)] || {K, V} <- maps:to_list(Map)],
    [${, lists:join($,, Pairs), $}];
json(List) when is_list(List) -> [$[, lists:join($,, [json(V) || V <- List]), $]];
json(Binary) when is_binary(Binary) -> [$", escape(binary_to_list(Binary)), $"];
json(true) -> "true";
json(false) -> "false";
json(unknown) -> "null";
json(Integer) when is_integer(Integer) -> integer_to_list(Integer).

escape([]) -> [];
escape([$" | Rest]) -> ["\\\"" | escape(Rest)];
escape([$\\ | Rest]) -> ["\\\\" | escape(Rest)];
escape([C | Rest]) when C < 32 -> [io_lib:format("\\u~4.16.0b", [C]) | escape(Rest)];
escape([C | Rest]) -> [C | escape(Rest)].
