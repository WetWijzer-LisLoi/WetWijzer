# frozen_string_literal: true

# Open item 60 (config/puma.rb): what the master's environment keeps when Puma re-executes it on SIGUSR2, the nightly
# restart of puma-restart.service.
#
# Puma restores the environment Bundler found at start (Bundler::ORIGINAL_ENV) and adds "-rbundler/setup" to RUBYOPT
# (Launcher#get_env), so that its default re-exec, `ruby <puma>`, loads the Gemfile. The new master then starts with
# RUBYOPT in its process environment, and the deploy receiver refuses a Puma environment that holds RUBYOPT
# (deploy/post_receive_safety.sh, "reserved key"): on 9 December 2026 the first deploy after the night's restart was
# refused. config/puma.rb re-executes through `bundle exec` instead, as systemd's ExecStart does, so Bundler sets
# itself up inside the new master, and drops the option here before the exec.
module PumaRestartEnvironment
  BUNDLER_SETUP = '-rbundler/setup'
  RESTART_COMMAND = 'bundle exec puma'

  # Removes "-rbundler/setup" from RUBYOPT, and RUBYOPT itself when nothing else is left in it.
  def self.drop_bundler_setup!(env = ENV)
    options = env['RUBYOPT'].to_s.split - [BUNDLER_SETUP]
    if options.empty?
      env.delete('RUBYOPT')
    else
      env['RUBYOPT'] = options.join(' ')
    end
  end
end
