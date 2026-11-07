# A small Rails app with Active Record on sqlite3. Requests go straight to the Rack app.
require 'rails'
require 'active_record/railtie'
require 'action_controller/railtie'
require 'rack/mock'

class ExampleApp < Rails::Application
  config.root = __dir__
  config.eager_load = false
  config.secret_key_base = 'example only'
  config.logger = Logger.new(IO::NULL)
  config.hosts.clear
  config.active_record.maintain_test_schema = false if config.active_record.respond_to?(:maintain_test_schema=)
  routes.append { get '/items', to: 'items#index' }
end
require 'tmpdir'
ENV['DATABASE_URL'] = "sqlite3:#{Dir.tmpdir.tr('\\', '/')}/rails.sqlite3"
ExampleApp.initialize!

ActiveRecord::Schema.verbose = false
ActiveRecord::Schema.define { create_table(:items) { |t| t.string :name } }
class Item < ActiveRecord::Base; end
class ItemsController < ActionController::API
  def index = render(json: Item.pluck(:name))
end
Item.create!(name: 'packed')

res = Rack::MockRequest.new(ExampleApp).get('/items', 'HTTP_HOST' => 'localhost')
puts Rails.version, res.status, res.body
