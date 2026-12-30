import gleeunit

@external(erlang, "kozo_storage_test_ffi", "prepare")
fn prepare_local_storage() -> Nil

pub fn main() -> Nil {
  prepare_local_storage()
  gleeunit.main()
}
