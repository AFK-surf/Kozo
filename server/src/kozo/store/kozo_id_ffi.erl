-module(kozo_id_ffi).
-export([now_ms/0, monotonic_ms/0, random_hex/1]).

now_ms() -> erlang:system_time(millisecond).
monotonic_ms() -> erlang:monotonic_time(millisecond).
random_hex(Bytes) -> binary:encode_hex(crypto:strong_rand_bytes(Bytes), lowercase).
