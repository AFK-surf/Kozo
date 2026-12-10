-module(kozo_http_ffi).
-export([rescue/1]).

%% Run Fun; a crash becomes {error, Description} (class, reason and stack, as text).
rescue(Fun) ->
    try
        {ok, Fun()}
    catch
        Class:Reason:Stack ->
            {error, unicode:characters_to_binary(
                      io_lib:format("~p", [#{class => Class, reason => Reason, stacktrace => Stack}]))}
    end.
