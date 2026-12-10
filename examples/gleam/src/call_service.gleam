// Run with: gleam run -m call_service
// Delegates to `simple_client` (`SimpleRpcClient`, compatible with both
// `start_service` and `standalone_server`).

import simple_client

pub fn main() {
  simple_client.main()
}
