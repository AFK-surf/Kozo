%% OTP's is a C library. Only certificates and RSA keys need it, and the simulation has none.
-module(asn1rt_nif).
-export([encode_per_complete/1, decode_ber_tlv/1, encode_ber_tlv/1]).
encode_per_complete(_) -> error(not_loaded).
decode_ber_tlv(_) -> error(not_loaded).
encode_ber_tlv(_) -> error(not_loaded).
