import gleeunit
import kozo_workers/ingress

pub fn main() {
  gleeunit.main()
}

fn no_data(_: BitArray) -> Result(Nil, Nil) {
  panic as "unexpected data"
}

pub fn empty_download_checks_the_read_test() {
  let read = fn(offset, length) {
    assert #(offset, length) == #(0, 0)
    Error(Nil)
  }
  assert ingress.pieces(0, 0, read, no_data) == Error(Nil)
  assert ingress.pieces(0, 0, fn(_, _) { Ok(<<>>) }, no_data) == Ok(Nil)
  assert ingress.pieces(0, 0, fn(_, _) { Ok(<<1>>) }, no_data) == Error(Nil)
}

pub fn mismatched_piece_stops_before_writing_test() {
  assert ingress.pieces(0, 2, fn(_, _) { Ok(<<1>>) }, no_data) == Error(Nil)
  assert ingress.pieces(0, 2, fn(_, _) { Ok(<<1, 2, 3>>) }, no_data)
    == Error(Nil)
}
