require_relative '../../spec_helper'
require 'chef/data_bag_item'
require 'chef/encrypted_data_bag_item'
require_relative '../../../libraries/helpers'

describe OSLOpenstack::Cookbook::Helpers do
  # safe_dig is private, so call it through a throwaway including class.
  let(:helper) do
    Class.new { include OSLOpenstack::Cookbook::Helpers }.new
  end

  def safe_dig(*args)
    helper.send(:safe_dig, *args)
  end

  describe '#safe_dig' do
    it 'walks a plain Hash to a leaf' do
      expect(safe_dig({ 'a' => { 'b' => 'c' } }, 'a', 'b')).to eq('c')
    end

    it 'returns nil when a key is missing' do
      expect(safe_dig({ 'a' => {} }, 'a', 'missing')).to be_nil
    end

    it 'returns nil when an intermediate value is not Hash-like' do
      expect(safe_dig({ 'a' => 'leaf-string' }, 'a', 'b')).to be_nil
    end

    it 'walks a Chef::DataBagItem' do
      item = Chef::DataBagItem.new
      item.raw_data = { 'id' => 'x', 'ha' => { 'vip_v4' => '10.0.0.1' } }
      expect(safe_dig(item, 'ha', 'vip_v4')).to eq('10.0.0.1')
    end

    # Encrypted bags are Chef::EncryptedDataBagItem, a sibling class rather
    # than a DataBagItem subclass, so safe_dig must match it explicitly.
    it 'walks a Chef::EncryptedDataBagItem' do
      secret = 'a' * 32
      enc_hash = {
        'id' => 'x',
        'ha' => Chef::EncryptedDataBagItem::Encryptor.new(
          { 'vip_v4' => '10.0.0.1' },
          secret
        ).for_encrypted_item,
      }
      item = Chef::EncryptedDataBagItem.new(enc_hash, secret)
      expect(safe_dig(item, 'ha', 'vip_v4')).to eq('10.0.0.1')
    end
  end

  describe '#openstack_local_api_endpoint' do
    let(:fqdn) { 'controller1.testing.osuosl.org' }

    before do
      allow(helper).to receive(:node).and_return(
        'fqdn' => fqdn,
        'ipaddress' => '10.0.0.2'
      )
    end

    it 'returns the per-host api_listen_ip when HA is configured' do
      allow(helper).to receive(:os_secrets).and_return(
        'ha' => { 'api_listen_ip' => { fqdn => '10.1.2.3' } }
      )
      expect(helper.openstack_local_api_endpoint).to eq('10.1.2.3')
    end

    it "falls back to node['ipaddress'] when HA isn't configured" do
      allow(helper).to receive(:os_secrets).and_return({})
      expect(helper.openstack_local_api_endpoint).to eq('10.0.0.2')
    end

    it "falls back to node['ipaddress'] when this node has no api_listen_ip entry" do
      allow(helper).to receive(:os_secrets).and_return(
        'ha' => { 'api_listen_ip' => { 'other.fqdn' => '10.1.2.99' } }
      )
      expect(helper.openstack_local_api_endpoint).to eq('10.0.0.2')
    end
  end

  describe '#openstack_tls_on_haproxy?' do
    it 'returns false when the ha block is absent' do
      allow(helper).to receive(:os_secrets).and_return({})
      expect(helper.openstack_tls_on_haproxy?).to be false
    end

    it 'returns true when the ha block is present' do
      allow(helper).to receive(:os_secrets).and_return(
        'ha' => { 'keepalived' => {} }
      )
      expect(helper.openstack_tls_on_haproxy?).to be true
    end
  end

  describe '#openstack_rabbit_quorum_queue?' do
    it 'returns false when messaging.quorum_queues is absent' do
      allow(helper).to receive(:os_secrets).and_return('messaging' => {})
      expect(helper.openstack_rabbit_quorum_queue?).to be false
    end

    it 'returns true when messaging.quorum_queues is set' do
      allow(helper).to receive(:os_secrets).and_return(
        'messaging' => { 'quorum_queues' => true }
      )
      expect(helper.openstack_rabbit_quorum_queue?).to be true
    end
  end

  describe '#openstack_rabbit_tls?' do
    it 'returns false when messaging.tls is absent' do
      allow(helper).to receive(:os_secrets).and_return('messaging' => {})
      expect(helper.openstack_rabbit_tls?).to be false
    end

    it 'returns true when messaging.tls is set' do
      allow(helper).to receive(:os_secrets).and_return('messaging' => { 'tls' => true })
      expect(helper.openstack_rabbit_tls?).to be true
    end
  end

  describe '#openstack_rabbit_ssl_ca_file' do
    it 'returns nil when unset (oslo falls back to the system trust store)' do
      allow(helper).to receive(:os_secrets).and_return('messaging' => {})
      expect(helper.openstack_rabbit_ssl_ca_file).to be_nil
    end

    it 'returns the configured path' do
      allow(helper).to receive(:os_secrets).and_return(
        'messaging' => { 'ssl_ca_file' => '/etc/pki/tls/certs/osl-chain.pem' }
      )
      expect(helper.openstack_rabbit_ssl_ca_file).to eq('/etc/pki/tls/certs/osl-chain.pem')
    end
  end

  describe 'conntrack helpers' do
    def stub_conntrack(conntrack)
      allow(helper).to receive(:os_secrets).and_return(
        'compute' => conntrack.nil? ? {} : { 'conntrack' => conntrack }
      )
    end

    describe '#openstack_conntrack_max' do
      it 'defaults when the conntrack block is absent' do
        stub_conntrack(nil)
        expect(helper.openstack_conntrack_max).to eq(2_097_152)
      end

      it 'returns the configured value' do
        stub_conntrack('max' => 4_194_304)
        expect(helper.openstack_conntrack_max).to eq(4_194_304)
      end
    end

    describe '#openstack_conntrack_tcp_timeout_established' do
      it 'defaults to a day rather than the kernel default of 5 days' do
        stub_conntrack(nil)
        expect(helper.openstack_conntrack_tcp_timeout_established).to eq(86_400)
      end

      it 'returns the configured value' do
        stub_conntrack('tcp_timeout_established' => 43_200)
        expect(helper.openstack_conntrack_tcp_timeout_established).to eq(43_200)
      end
    end

    describe '#openstack_conntrack_hashsize' do
      it 'derives a quarter of the default max' do
        stub_conntrack(nil)
        expect(helper.openstack_conntrack_hashsize).to eq(524_288)
      end

      # The hashtable does not scale with the sysctl, so an overridden max
      # has to carry through to the module parameter.
      it 'derives a quarter of an overridden max' do
        stub_conntrack('max' => 4_194_304)
        expect(helper.openstack_conntrack_hashsize).to eq(1_048_576)
      end

      it 'prefers an explicit hashsize over the derived value' do
        stub_conntrack('max' => 4_194_304, 'hashsize' => 65_536)
        expect(helper.openstack_conntrack_hashsize).to eq(65_536)
      end
    end
  end

  describe '#openstack_virsh_secret?' do
    def stub_secret(stdout)
      allow(helper).to receive(:shell_out)
        .with('virsh', 'secret-get-value', 'uuid-1').and_return(double(stdout: stdout))
    end

    it 'is true when libvirt holds the key' do
      stub_secret("AQAj==\n")
      expect(helper.openstack_virsh_secret?('uuid-1', 'AQAj==')).to be true
    end

    it 'is false for another key, or none' do
      stub_secret('AQBz==')
      expect(helper.openstack_virsh_secret?('uuid-1', 'AQAj==')).to be false
      stub_secret('')
      expect(helper.openstack_virsh_secret?('uuid-1', 'AQAj==')).to be false
    end
  end

  describe '#openstack_libvirt_modular_units' do
    it 'lists the eight modular daemons, their sockets and virtproxyd\'s TCP and TLS sockets' do
      units = helper.openstack_libvirt_modular_units
      expect(units.size).to eq(34)
      expect(units.count { |u| u.end_with?('.service') }).to eq(8)
      expect(units).to include('virtqemud.service', 'virtqemud-admin.socket', 'virtnetworkd-ro.socket',
                               'virtproxyd-tcp.socket', 'virtproxyd-tls.socket')
      expect(units.grep(/^libvirtd|^virtlogd|^virtlockd/)).to be_empty
    end
  end

  describe '#openstack_libvirtd_socket_down?' do
    def stub_states(*states)
      allow(helper).to receive(:shell_out)
        .with('systemctl', 'is-active', 'libvirtd.service', 'libvirtd.socket', 'libvirtd-ro.socket',
              'libvirtd-admin.socket', 'libvirtd-tcp.socket')
        .and_return(double(stdout: states.join("\n") + "\n"))
    end

    it 'is false when libvirtd and all four sockets are active' do
      stub_states(*%w(active) * 5)
      expect(helper.openstack_libvirtd_socket_down?).to be false
    end

    it 'is true when libvirtd runs without one of its sockets' do
      stub_states('active', 'active', 'inactive', 'active', 'active')
      expect(helper.openstack_libvirtd_socket_down?).to be true
      stub_states('active', 'active', 'active', 'active', 'failed')
      expect(helper.openstack_libvirtd_socket_down?).to be true
    end

    it 'is false when libvirtd is not running' do
      stub_states(*%w(inactive) * 5)
      expect(helper.openstack_libvirtd_socket_down?).to be false
    end
  end

  describe '#openstack_rabbitmq_policy?' do
    def stub_list_policies(stdout)
      allow(helper).to receive(:shell_out!)
        .with('rabbitmqctl -q list_policies -p x86').and_return(double(stdout: stdout))
    end

    it 'is true when the policy exists on the vhost' do
      stub_list_policies("x86\tstale-heat-queues\t^(heat-engine-listener|engine_worker)\\.\tqueues\t{\"expires\":3600000}\t0\n")
      expect(helper.openstack_rabbitmq_policy?('x86', 'stale-heat-queues')).to be true
    end

    it 'is false when the vhost has no such policy' do
      stub_list_policies('')
      expect(helper.openstack_rabbitmq_policy?('x86', 'stale-heat-queues')).to be false
    end
  end

  describe '#openstack_rabbitmq_join_needed?' do
    let(:primary) { 'rabbit@mq1.bak.osuosl.org' }

    def stub_cluster_status(stdout)
      status = double(stdout: stdout)
      allow(status).to receive(:error!)
      allow(helper).to receive(:shell_out).with('rabbitmqctl cluster_status').and_return(status)
    end

    it 'is false on the primary itself (multi-label domain -> short hostname)' do
      allow(helper).to receive(:node).and_return('hostname' => 'mq1')
      expect(helper).to_not receive(:shell_out)
      expect(helper.openstack_rabbitmq_join_needed?(primary)).to be false
    end

    it 'is false on a secondary already clustered with the primary' do
      allow(helper).to receive(:node).and_return('hostname' => 'mq2')
      stub_cluster_status("Running Nodes\n\nrabbit@mq1.bak.osuosl.org\nrabbit@mq2.bak.osuosl.org\n")
      expect(helper.openstack_rabbitmq_join_needed?(primary)).to be false
    end

    it 'is true on an unclustered secondary' do
      allow(helper).to receive(:node).and_return('hostname' => 'mq2')
      stub_cluster_status("Running Nodes\n\nrabbit@mq2.bak.osuosl.org\n")
      expect(helper.openstack_rabbitmq_join_needed?(primary)).to be true
    end

    it 'does not conflate the primary hostname with one it prefixes' do
      allow(helper).to receive(:node).and_return('hostname' => 'mq10')
      stub_cluster_status("Running Nodes\n\nrabbit@mq10.bak.osuosl.org\n")
      expect(helper.openstack_rabbitmq_join_needed?(primary)).to be true
    end
  end

  describe '#openstack_transport_url' do
    let(:messaging) do
      { 'user' => 'openstack', 'pass' => 's3cret',
        'endpoint' => ['mq2.example.org', 'mq1.example.org', 'mq3.example.org'] }
    end

    it 'sorts endpoints, uses :5672, and the default vhost (empty path)' do
      allow(helper).to receive(:os_secrets).and_return('messaging' => messaging)
      expect(helper.openstack_transport_url).to eq(
        'rabbit://openstack:s3cret@mq1.example.org:5672,' \
        'openstack:s3cret@mq2.example.org:5672,' \
        'openstack:s3cret@mq3.example.org:5672/'
      )
    end

    it 'renders a named vhost as the URL path and uses :5671 under TLS' do
      allow(helper).to receive(:os_secrets).and_return(
        'messaging' => messaging.merge('vhost' => 'x86', 'tls' => true)
      )
      expect(helper.openstack_transport_url).to eq(
        'rabbit://openstack:s3cret@mq1.example.org:5671,' \
        'openstack:s3cret@mq2.example.org:5671,' \
        'openstack:s3cret@mq3.example.org:5671/x86'
      )
    end

    it "treats an explicit '/' vhost as the default (empty path)" do
      allow(helper).to receive(:os_secrets).and_return(
        'messaging' => messaging.merge('vhost' => '/')
      )
      expect(helper.openstack_transport_url).to end_with(':5672/')
    end
  end

  describe '#haproxy_running?' do
    it 'is true when systemctl is-active exits 0' do
      shellout = instance_double(Mixlib::ShellOut, exitstatus: 0)
      allow(helper).to receive(:shell_out)
        .with('systemctl is-active --quiet haproxy').and_return(shellout)
      expect(helper.haproxy_running?).to be true
    end

    it 'is false when systemctl is-active exits non-zero' do
      shellout = instance_double(Mixlib::ShellOut, exitstatus: 3)
      allow(helper).to receive(:shell_out)
        .with('systemctl is-active --quiet haproxy').and_return(shellout)
      expect(helper.haproxy_running?).to be false
    end

    it 'is false (not raising) when systemctl is unavailable' do
      allow(helper).to receive(:shell_out).and_raise(Errno::ENOENT)
      expect(helper.haproxy_running?).to be false
    end
  end

  describe '#kernel_module_available?' do
    it 'is true when modinfo finds the module' do
      shellout = instance_double(Mixlib::ShellOut, exitstatus: 0)
      allow(helper).to receive(:shell_out).with('modinfo', '-n', 'kvm_hv').and_return(shellout)
      expect(helper.kernel_module_available?('kvm_hv')).to be true
    end

    it 'is false when the module is built in or missing' do
      shellout = instance_double(Mixlib::ShellOut, exitstatus: 1)
      allow(helper).to receive(:shell_out).with('modinfo', '-n', 'kvm_hv').and_return(shellout)
      expect(helper.kernel_module_available?('kvm_hv')).to be false
    end

    it 'is false (not raising) when modinfo is unavailable' do
      allow(helper).to receive(:shell_out).and_raise(Errno::ENOENT)
      expect(helper.kernel_module_available?('kvm_hv')).to be false
    end
  end

  describe '#openstack_keystone_reachable?' do
    before do
      allow(helper).to receive(:os_secrets)
        .and_return('identity' => { 'endpoint' => 'controller.testing.osuosl.org' })
    end

    it 'is true when a TCP connect to the VIP:5000 succeeds' do
      socket = instance_double(TCPSocket, close: nil)
      allow(TCPSocket).to receive(:new)
        .with('controller.testing.osuosl.org', 5000).and_return(socket)
      expect(helper.openstack_keystone_reachable?).to be true
    end

    it 'is false (not raising) when the VIP is unreachable' do
      allow(TCPSocket).to receive(:new).and_raise(Errno::EHOSTUNREACH)
      expect(helper.openstack_keystone_reachable?).to be false
    end
  end

  describe '#openstack_wait_for_keystone' do
    before do
      allow(helper).to receive(:os_secrets)
        .and_return('identity' => { 'endpoint' => 'controller.testing.osuosl.org' })
      allow(helper).to receive(:sleep)
    end

    it 'returns once keystone becomes reachable' do
      allow(helper).to receive(:openstack_keystone_reachable?)
        .and_return(false, false, true)
      expect { helper.openstack_wait_for_keystone }.not_to raise_error
    end

    it 'raises after exhausting the attempt budget' do
      allow(helper).to receive(:openstack_keystone_reachable?).and_return(false)
      expect { helper.openstack_wait_for_keystone }.to raise_error(/unreachable after/)
    end
  end

  describe '#openstack_ha_services' do
    let(:services) { helper.openstack_ha_services }

    it 'marks the services that already serve TLS today' do
      tls_services = services.select { |s| s[:tls] }.map { |s| s[:name] }
      expect(tls_services).to contain_exactly(
        'keystone', 'novnc', 'horizon-https'
      )
    end

    it 'leaves the http endpoints unmarked' do
      plain_services = services.reject { |s| s[:tls] }.map { |s| s[:name] }
      expect(plain_services).to contain_exactly(
        'glance-api', 'nova-api', 'nova-metadata', 'placement',
        'neutron-server', 'cinder-api', 'heat-api', 'heat-cfn',
        'horizon-http'
      )
    end

    it 'tags horizon-http as a redirect-only listener' do
      horizon_http = services.find { |s| s[:name] == 'horizon-http' }
      expect(horizon_http[:redirect_to_https]).to be true
    end

    it 'does not tag any tls listener as redirect_to_https' do
      tls_redirects = services.select { |s| s[:tls] && s[:redirect_to_https] }
      expect(tls_redirects).to be_empty
    end

    it 'gives only glance-api a longer timeout' do
      timeouts = services.select { |s| s[:timeout] }.to_h { |s| [s[:name], s[:timeout]] }
      expect(timeouts).to eq('glance-api' => '5m')
    end
  end

  describe '#openstack_db_node?' do
    def with_ha(primary)
      secrets = primary.nil? ? {} : { 'ha' => { 'keepalived' => { 'primary' => primary } } }
      allow(helper).to receive(:os_secrets).and_return(secrets)
      allow(helper).to receive(:node).and_return('fqdn' => 'controller1.example.org')
    end

    it 'is true without an ha block' do
      with_ha(nil)
      expect(helper.openstack_db_node?).to be true
    end

    it 'is true on the keepalived primary' do
      with_ha('controller1.example.org' => true, 'controller2.example.org' => false)
      expect(helper.openstack_db_node?).to be true
    end

    it 'is false on a controller the bag marks as not primary' do
      with_ha('controller1.example.org' => false, 'controller2.example.org' => true)
      expect(helper.openstack_db_node?).to be false
    end

    it 'is true for a controller the ha block does not list' do
      with_ha('other.example.org' => true)
      expect(helper.openstack_db_node?).to be true
    end
  end

  describe 'release helpers' do
    let(:run_state) { {} }

    before do
      allow(helper).to receive(:node).and_return(
        'platform_version' => '9.6', 'kernel' => { 'machine' => 'x86_64' }
      )
      allow(helper.node).to receive(:run_state).and_return(run_state)
    end

    def stub_rpm(provides: '', names: '')
      allow(helper).to receive(:shell_out)
        .with('rpm', '-qa', '--qf', '[%{PROVIDENAME}\n]', 'osuosl-openstack-*')
        .and_return(double(stdout: provides))
      allow(helper).to receive(:shell_out)
        .with('rpm', '-qa', '--qf', '%{NAME}\n', 'osuosl-openstack-*')
        .and_return(double(stdout: names))
    end

    describe '#openstack_release_installed' do
      it 'reads the release marker' do
        stub_rpm(provides: "osuosl-openstack-keystone\nosuosl-openstack-release(yoga)\nosuosl-openstack-release(yoga)\n")
        expect(helper.openstack_release_installed).to eq 'yoga'
      end

      it 'treats venv RPMs without a marker as yoga' do
        stub_rpm(names: "osuosl-openstack-selinux\nosuosl-openstack-cli\n")
        expect(helper.openstack_release_installed).to eq 'yoga'
      end

      it 'is nil on a node with only the SELinux policy' do
        stub_rpm(names: "osuosl-openstack-selinux\n")
        expect(helper.openstack_release_installed).to be_nil
      end

      it 'raises on mixed markers' do
        stub_rpm(provides: "osuosl-openstack-release(yoga)\nosuosl-openstack-release(zed)\n")
        expect { helper.openstack_release_installed }.to raise_error(RuntimeError, /Mixed OpenStack release markers installed: yoga, zed/)
      end

      it 'asks rpm once per run' do
        stub_rpm(provides: "osuosl-openstack-release(yoga)\n")
        2.times { helper.openstack_release_installed }
        expect(helper).to have_received(:shell_out).with('rpm', '-qa', '--qf', '[%{PROVIDENAME}\n]', 'osuosl-openstack-*').once
      end

      # A new node installs zed in its first recipe; later recipes in that run must not read yoga
      it 'keeps a new node new for the whole run' do
        stub_rpm
        expect(helper.openstack_release_installed).to be_nil
        stub_rpm(provides: "osuosl-openstack-release(zed)\n", names: "osuosl-openstack-keystone\n")
        expect(helper.openstack_release_installed).to be_nil
      end
    end

    describe '#openstack_release_cloud' do
      let(:query) { 'osl-openstack_databag_item:x86 AND osl-openstack_node_type:controller AND chef_environment:production' }

      before do
        allow(helper.node).to receive(:[]).and_call_original
        allow(helper.node).to receive(:[]).with('osl-openstack').and_return('databag_item' => 'x86')
        allow(helper.node).to receive(:chef_environment).and_return('production')
      end

      def controller(installed)
        { 'osl-openstack' => installed ? { 'release' => { 'installed' => installed } } : {} }
      end

      it 'is the oldest release the controllers run' do
        allow(helper).to receive(:search).with(:node, query).and_return([controller('zed'), controller('yoga')])
        expect(helper.openstack_release_cloud).to eq 'yoga'
      end

      it 'ignores controllers that have not reported a release' do
        allow(helper).to receive(:search).with(:node, query).and_return([controller(nil), controller('zed')])
        expect(helper.openstack_release_cloud).to eq 'zed'
      end

      it 'is nil in a new cloud, and searches once per run' do
        allow(helper).to receive(:search).with(:node, query).and_return([])
        2.times { expect(helper.openstack_release_cloud).to be_nil }
        expect(helper).to have_received(:search).once
      end
    end

    describe '#openstack_release_target' do
      it 'defaults to yoga' do
        allow(helper).to receive(:os_secrets).and_return({})
        expect(helper.openstack_release_target).to eq 'yoga'
      end

      it 'reads the bag' do
        allow(helper).to receive(:os_secrets).and_return('release' => 'zed')
        expect(helper.openstack_release_target).to eq 'zed'
      end

      it 'raises on an unknown release' do
        allow(helper).to receive(:os_secrets).and_return('release' => 'xena')
        expect { helper.openstack_release_target }.to raise_error(RuntimeError, /Unknown OpenStack release 'xena'/)
      end
    end

    describe '#openstack_release_action' do
      it 'does nothing on a new node or on the target' do
        expect(helper.openstack_release_action(nil, 'zed')).to eq :none
        expect(helper.openstack_release_action('yoga', 'yoga')).to eq :none
      end

      it 'stages the next release' do
        expect(helper.openstack_release_action('yoga', 'zed')).to eq :stage
      end

      it 'raises instead of downgrading' do
        expect { helper.openstack_release_action('zed', 'yoga') }.to raise_error(RuntimeError, /older than the installed zed/)
      end

      it 'raises instead of skipping a release' do
        allow(helper).to receive(:openstack_releases).and_return(%w(xena yoga zed))
        expect { helper.openstack_release_action('xena', 'zed') }.to raise_error(RuntimeError, /more than one release past the installed xena/)
      end
    end

    describe '#openstack_release_published?' do
      let(:http) { double('http') }

      before do
        allow(Net::HTTP).to receive(:start)
          .with('ftp.osuosl.org', 443, use_ssl: true, open_timeout: 10, read_timeout: 10).and_yield(http)
      end

      it 'is true when repomd.xml answers' do
        allow(http).to receive(:head).with('/pub/osl/repos/yum/9/openstack/zed/x86_64/repodata/repomd.xml')
                                     .and_return(Net::HTTPOK.new('1.1', '200', 'OK'))
        expect(helper.openstack_release_published?('zed')).to be true
      end

      it 'is false on a 404' do
        allow(http).to receive(:head).and_return(Net::HTTPNotFound.new('1.1', '404', 'Not Found'))
        expect(helper.openstack_release_published?('zed')).to be false
      end

      it 'is false when the mirror is unreachable' do
        allow(Net::HTTP).to receive(:start).and_raise(Errno::ECONNREFUSED)
        expect(helper.openstack_release_published?('zed')).to be false
      end
    end
  end

  describe '#openstack_db_sync_needed?' do
    let(:marker) { '/var/lib/osl-openstack/db-sync/nova' }

    before do
      allow(helper).to receive(:shell_out!)
        .with('rpm', '-q', '--qf', '%{EPOCH}:%{VERSION}-%{RELEASE}', 'osuosl-openstack-nova-controller')
        .and_return(double(stdout: '(none):25.3.0-2.el9'))
    end

    it 'is true when no marker exists' do
      allow(File).to receive(:exist?).with(marker).and_return(false)
      expect(helper.openstack_db_sync_needed?('nova', 'osuosl-openstack-nova-controller')).to be true
    end

    it 'is false when the marker holds the installed version' do
      allow(File).to receive(:exist?).with(marker).and_return(true)
      allow(File).to receive(:read).with(marker).and_return("(none):25.3.0-2.el9\n")
      expect(helper.openstack_db_sync_needed?('nova', 'osuosl-openstack-nova-controller')).to be false
    end

    it 'is true when the installed version moved past the marker' do
      allow(File).to receive(:exist?).with(marker).and_return(true)
      allow(File).to receive(:read).with(marker).and_return('(none):25.3.0-1.el9')
      expect(helper.openstack_db_sync_needed?('nova', 'osuosl-openstack-nova-controller')).to be true
    end
  end

  describe '#openstack_horizon_assets_stale?' do
    let(:marker) { '/var/lib/osl-openstack/horizon-assets' }

    before do
      allow(helper).to receive(:shell_out!)
        .with('rpm', '-q', '--qf', '%{EPOCH}:%{VERSION}-%{RELEASE}', 'osuosl-openstack-horizon')
        .and_return(double(stdout: '(none):23.0.2-1.el9'))
    end

    it 'is true when no marker exists' do
      allow(File).to receive(:exist?).with(marker).and_return(false)
      expect(helper.openstack_horizon_assets_stale?).to be true
    end

    it 'is false when the marker holds the installed version' do
      allow(File).to receive(:exist?).with(marker).and_return(true)
      allow(File).to receive(:read).with(marker).and_return("(none):23.0.2-1.el9\n")
      expect(helper.openstack_horizon_assets_stale?).to be false
    end

    it 'is true when the installed version moved past the marker' do
      allow(File).to receive(:exist?).with(marker).and_return(true)
      allow(File).to receive(:read).with(marker).and_return('(none):22.1.1-1.el9')
      expect(helper.openstack_horizon_assets_stale?).to be true
    end
  end

  describe '#openstack_horizon_clear_template_cache_cmd' do
    let(:cmd) { helper.openstack_horizon_clear_template_cache_cmd }

    it 'runs the Horizon venv django-admin shell' do
      expect(cmd).to start_with('/opt/openstack/horizon/bin/django-admin shell --settings=openstack_dashboard.settings -c "')
    end

    it 'clears the Angular fragment of every theme' do
      expect(cmd).to include("make_template_fragment_key('angular', ['template_cache_preloads', t[0]])")
      expect(cmd).to include('for t in get_themes():')
    end

    it 'ignores a failed clear and has no trailing newline' do
      expect(cmd).to end_with('" || true')
    end
  end

  describe '#openstack_python_sitelib' do
    it 'points into the service venv' do
      expect(helper.openstack_python_sitelib('nova-compute')).to eq('/opt/openstack/nova-compute/lib/python3.9/site-packages')
    end
  end

  describe '#openstack_messaging_template_vars' do
    it 'bundles the rabbit and transport settings every service template takes' do
      allow(helper).to receive(:os_secrets).and_return(
        'messaging' => { 'user' => 'openstack', 'pass' => 'p', 'endpoint' => 'mq1', 'tls' => true }
      )
      expect(helper.openstack_messaging_template_vars).to eq(
        rabbit_quorum_queue: false,
        rabbit_tls: true,
        rabbit_ssl_ca_file: nil,
        transport_url: 'rabbit://openstack:p@mq1:5671/'
      )
    end
  end

  describe 'database naming' do
    before do
      allow(helper).to receive(:os_secrets).and_return(
        'database_server' => { 'suffix' => 'x86', 'endpoint' => 'db.example.org' },
        'image' => { 'db' => { 'user' => 'glance', 'pass' => 'secret' } }
      )
    end

    it { expect(helper.openstack_db_name('image')).to eq('glance_x86') }
    it { expect(helper.openstack_db_user('image')).to eq('glance_x86') }
    it do
      expect(helper.openstack_database_connection('image')).to eq(
        'mysql+pymysql://glance_x86:secret@db.example.org:3306/glance_x86'
      )
    end
  end

  describe 'per-host data bag lookups' do
    let(:fqdn) { 'node1.example.org' }

    before { allow(helper).to receive(:node).and_return('fqdn' => fqdn) }

    it 'falls back when the compute and image keys are absent' do
      allow(helper).to receive(:os_secrets).and_return('compute' => {}, 'image' => {})
      expect(helper.openstack_pci_alias).to be_nil
      expect(helper.openstack_pci_passthrough_whitelist).to be_nil
      expect(helper.openstack_local_storage_compute).to be false
      expect(helper.openstack_cinder_disabled?).to be false
      expect(helper.openstack_local_storage_image).to be false
    end

    it 'returns the value keyed by this node' do
      allow(helper).to receive(:os_secrets).and_return(
        'compute' => {
          'pci_alias' => { fqdn => 'alias' },
          'pci_passthrough_whitelist' => { fqdn => 'wl' },
          'local_storage' => { fqdn => true },
          'cinder_disabled' => { fqdn => true },
        },
        'image' => { 'local_storage' => { fqdn => true } }
      )
      expect(helper.openstack_pci_alias).to eq('alias')
      expect(helper.openstack_pci_passthrough_whitelist).to eq('wl')
      expect(helper.openstack_local_storage_compute).to be true
      expect(helper.openstack_cinder_disabled?).to be true
      expect(helper.openstack_local_storage_image).to be true
    end
  end
end
