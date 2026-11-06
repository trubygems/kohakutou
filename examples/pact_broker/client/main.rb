# The pact-broker command line as a single binary.
require 'pact_broker/client/cli/broker'
$0 = 'pact-broker'  # Thor's help names the program after this, which is otherwise main.rb
PactBroker::Client::CLI::Broker.start
