# frozen_string_literal: true

# The test environment is used exclusively to run your application's
# test suite. You never need to work with it otherwise. Remember that
# your test database is "scratch space" for the test suite and is wiped
# and recreated between test runs. Don't rely on the data there!

Rails.application.configure do
  # Settings specified here will take precedence over those in config/application.rb.

  # While tests run files are not watched, reloading is not necessary.
  config.enable_reloading = false

  # Eager loading loads your entire application. When running a single test locally,
  # this is usually not necessary, and can slow down your test suite. However, it's
  # recommended that you enable it in continuous integration systems to ensure eager
  # loading is working properly before deploying your code.
  config.eager_load = ENV['CI'].present?

  # Configure public file server for tests with cache-control for performance.
  config.public_file_server.headers = { 'cache-control' => 'public, max-age=3600' }

  # Show full error reports.
  config.consider_all_requests_local = true
  config.cache_store = :null_store

  # Render exception templates for rescuable exceptions and raise for other exceptions.
  config.action_dispatch.show_exceptions = :rescuable

  # Tests must never open SMTP connections: without this line the mailer
  # inherited the global default (:smtp) and every deliver_now in the suite
  # attempted a real delivery (found via FBL-032's outbox drain tests).
  config.action_mailer.delivery_method = :test

  # Mailed links, as staging and production build them. This must be set
  # here, before ActionMailer loads: eager loading (CI=1) loads it during boot.
  config.action_mailer.default_url_options = { host: 'staging.wetwijzer.be', protocol: 'https' }

  # Disable request forgery protection in test environment.
  config.action_controller.allow_forgery_protection = false

  # Store uploaded files on the local file system in a temporary directory.
  config.active_storage.service = :test

  # Print deprecation notices to the stderr.
  config.active_support.deprecation = :stderr

  # Raise error when a before_action's only/except options reference missing actions.
  config.action_controller.raise_on_missing_callback_actions = true

  # Avoid using schema.rb for test DB; run migrations instead to work around
  # SQLite virtual table dumper issues. Also prevent schema dump after migrations.
  config.active_record.maintain_test_schema = false
  config.active_record.dump_schema_after_migration = false

  # Include pending migrations only for tests so development isn't blocked
  config.paths['db/migrate'] << Rails.root.join('db', 'migrate_pending').to_s

  # Each worker of scripts/ops/parallel_tests.rb writes a log of its own (WetWijzer.log_file_name, config/application.rb).
  config.paths['log'] = "log/#{WetWijzer.log_file_name('test')}"
end
