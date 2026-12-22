require 'shellwords'

# Defaults cover the single-node suite; multi-node passes vhost, vhost_user, cluster_size
# and cmr_target_group_size, and only single-node sets nrpe_checks and vhost_pass
vhost = input('vhost')
vhost_user = input('vhost_user')
cluster_size = input('cluster_size')
cmr_target_group_size = input('cmr_target_group_size')
nrpe_checks = input('nrpe_checks')
vhost_pass = input('vhost_pass')

control 'messaging_tier' do
  describe service('rabbitmq-server') do
    it { should be_enabled }
    it { should be_running }
  end

  # tls_only: AMQPS on 5671 up, plaintext 5672 listener gone.
  describe port(5671) do
    it { should be_listening }
    its('protocols') { should include 'tcp' }
  end
  describe port(5672) do
    it { should_not be_listening }
  end

  # rabbitmq.conf: TLS ssl_options + tls_only.
  describe file('/etc/rabbitmq/rabbitmq.conf') do
    it { should exist }
    its('content') { should match(/^listeners\.ssl\.default = 5671$/) }
    its('content') { should match(%r{^ssl_options\.certfile = /etc/rabbitmq/ssl/certs/cert\.pem$}) }
    its('content') { should match(%r{^ssl_options\.keyfile = /etc/rabbitmq/ssl/private/key\.pem$}) }
    its('content') { should match(/^listeners\.tcp = none$/) }
  end

  # CMR config, multi-node tier only (new members auto-join quorum queues).
  if cmr_target_group_size > 0
    describe file('/etc/rabbitmq/rabbitmq.conf') do
      its('content') { should match(/^quorum_queue\.continuous_membership_reconciliation\.enabled = true$/) }
      its('content') { should match(/^quorum_queue\.continuous_membership_reconciliation\.target_group_size = #{cmr_target_group_size}$/) }
    end
  end

  # Wildcard cert deployed rabbitmq-readable for the TLS listener.
  describe file('/etc/rabbitmq/ssl/private/key.pem') do
    it { should exist }
    it { should be_owned_by 'rabbitmq' }
  end

  # Multi-node: all members clustered and online. (The vhost check below
  # is an implicit cluster test - it only reaches a secondary via Khepri.)
  if cluster_size > 1
    describe command("rabbitmqctl -t 60 await_online_nodes #{cluster_size}") do
      its('exit_status') { should eq 0 }
    end
  end

  # Management (15672) + prometheus (15692) plugins.
  describe port(15672) do
    it { should be_listening }
  end
  describe port(15692) do
    it { should be_listening }
  end

  # Main user tagged administrator for the management UI.
  describe command('rabbitmqctl -q list_users') do
    its('stdout') { should match(/^openstack\s+\[administrator\]/) }
  end

  # Per-cloud vhost + user with vhost-scoped permissions.
  describe command('rabbitmqctl -q list_vhosts') do
    its('stdout') { should match(/^#{Regexp.escape(vhost)}$/) }
  end
  describe command("rabbitmqctl -q list_permissions -p #{vhost}") do
    its('stdout') { should match(/^#{Regexp.escape(vhost_user)}\s+\.\*\s+\.\*\s+\.\*/) }
  end

  # The password reached the broker intact, metacharacters and all
  unless vhost_pass.to_s.empty?
    describe command("rabbitmqctl authenticate_user #{Shellwords.escape(vhost_user)} #{Shellwords.escape(vhost_pass)}") do
      its('exit_status') { should eq 0 }
    end
  end

  # dnf-automatic must leave the broker and Erlang alone
  describe file('/etc/dnf/automatic.conf') do
    its('content') { should match(/^exclude = .*rabbitmq-server erlang\*/) }
  end

  # Leaked heat RPC queues expire after an hour of disuse.
  describe command("rabbitmqctl -q list_policies -p #{vhost}") do
    its('stdout') { should match(/stale-heat-queues\s+\^\(heat-engine-listener\|engine_worker\)/) }
  end

  # Multi-node services declare quorum queues; reply and fanout queues
  # stay classic, so only assert one quorum queue exists.
  if cmr_target_group_size > 0
    describe command("rabbitmqctl -q list_queues -p #{vhost} type") do
      its('exit_status') { should eq 0 }
      its('stdout') { should match(/^quorum$/) }
    end
  end

  # NRPE checks from osl-openstack::mon, run exactly as NRPE would (as
  # the nrpe user, through its sudo grant).
  if nrpe_checks
    %w(
      check_rabbitmq_running
      check_rabbitmq_alarms
      check_rabbitmq_cluster
      check_rabbitmq_listener
      check_rabbitmq_queues
    ).each do |chk|
      describe file("/etc/nagios/nrpe.d/#{chk}.cfg") do
        it { should exist }
      end
    end

    %w(check_running check_alarms).each do |chk|
      describe command("sudo -u nrpe sudo /usr/sbin/rabbitmq-diagnostics -q #{chk}") do
        its('exit_status') { should eq 0 }
      end
    end
    describe command('sudo -u nrpe sudo /usr/sbin/rabbitmq-diagnostics -q check_port_listener 5671') do
      its('exit_status') { should eq 0 }
    end

    # The nrpe.cfg fold must put diagnostics' stderr on stdout and remap its
    # sysexits code to CRITICAL (2)
    describe command('sudo -u nrpe sh -c "sudo /usr/sbin/rabbitmq-diagnostics -q check_port_listener 9999 2>&1 || exit 2"') do
      its('exit_status') { should eq 2 }
      its('stdout') { should_not be_empty }
    end

    # Queue-count plugin: OK at sane thresholds, WARNING at warn 0 (a
    # bare tier has zero queues, and 0 >= 0 trips the threshold).
    describe command('sudo -u nrpe /usr/lib64/nagios/plugins/check_rabbitmq_queues 2000 3000') do
      its('exit_status') { should eq 0 }
      its('stdout') { should match(/^RABBITMQ QUEUES OK: \d+ queues$/) }
    end
    describe command('sudo -u nrpe /usr/lib64/nagios/plugins/check_rabbitmq_queues 0 3000') do
      its('exit_status') { should eq 1 }
    end

    # The cluster plugin: OK at the real member count, CRITICAL when a
    # member is missing (expected count + 1 can never be satisfied).
    describe command("sudo -u nrpe /usr/lib64/nagios/plugins/check_rabbitmq_cluster #{cluster_size}") do
      its('exit_status') { should eq 0 }
      its('stdout') { should match(%r{OK: #{cluster_size}/#{cluster_size} nodes running}) }
    end
    describe command("sudo -u nrpe /usr/lib64/nagios/plugins/check_rabbitmq_cluster #{cluster_size + 1}") do
      its('exit_status') { should eq 2 }
      its('stdout') { should match(%r{CRITICAL: #{cluster_size}/#{cluster_size + 1} nodes running}) }
    end
  end
end
