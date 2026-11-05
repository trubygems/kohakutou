# frozen_string_literal: true

require 'sequel'
require 'pact_broker'

# The packed filesystem is read-only, so the broker's own database lives on a real path.
database = ENV.fetch('PACT_BROKER_DATABASE_NAME', 'pact_broker.sqlite3')

app = PactBroker::App.new do |config|
  # Left unset, pages link their assets relative to the host they were requested on.
  config.base_urls = ENV['PACT_BROKER_BASE_URLS'] if ENV['PACT_BROKER_BASE_URLS']
  config.log_stream = 'stdout'
  config.auto_migrate_db = true
  config.auto_migrate_db_data = true
  config.use_hal_browser = true
  config.database_connection = Sequel.connect(adapter: 'sqlite', database: database, encoding: 'utf8')
end
run app
