require_relative '../../spec_helper'

describe 'osl-openstack::ha' do
  ALL_PLATFORMS.each do |pltfrm|
    context "#{pltfrm[:platform]} #{pltfrm[:version]}" do
      cached(:chef_run) do
        ChefSpec::SoloRunner.new(pltfrm).converge(described_recipe)
      end

      before do
        allow_any_instance_of(OSLOpenstack::Cookbook::Helpers).to receive(:haproxy_running?).and_return(false)
        stub_data_bag_item('openstack', 'x86').and_return(
          'ha' => {
            'keepalived' => {
              'primary' => { 'fauxhai.local' => true },
              'interface' => { 'fauxhai.local' => 'eth1' },
              'priority' => { 'fauxhai.local' => 100 },
              'virtual_router_id' => 1,
              'auth_pass' => 'auth_pass',
              # CIDR notation - keepalived gets the full string,
              # haproxy bind directives must use the stripped form.
              'vip_v4' => '192.168.60.10/24',
              'vip_v6' => 'fc00::10/64',
            },
            'api_listen_ip' => {
              'fauxhai.local' => '192.168.60.11',
            },
            'haproxy' => {
              'stats_user' => 'admin',
              'stats_pass' => 'stats_pass',
            },
          }
        )
      end

      it 'converges successfully' do
        expect { chef_run }.to_not raise_error
      end

      it 'tells osl-apache it is behind a load balancer' do
        # So Apache trusts X-Forwarded-For / X-Forwarded-Proto from
        # haproxy and REMOTE_ADDR reflects the real client.
        expect(chef_run.node['osl-apache']['behind_loadbalancer']).to be true
      end

      it 'passes the VIP to keepalived in CIDR form' do
        expect(chef_run).to create_keepalived_vrrp_instance('openstack-ipv4').with(
          virtual_ipaddress: ['192.168.60.10/24']
        )
        expect(chef_run).to create_keepalived_vrrp_instance('openstack-ipv6').with(
          virtual_ipaddress: ['fc00::10/64']
        )
      end

      it 'has the master re-announce both VIPs every 10 seconds' do
        %w(openstack-ipv4 openstack-ipv6).each do |vrrp|
          expect(chef_run).to create_keepalived_vrrp_instance(vrrp).with(garp_master_refresh: 10)
        end
      end

      it 'strips the CIDR and appends ssl crt to tls listeners' do
        # keystone binds carry `ssl crt`, so a missed CIDR strip would show as
        # '192.168.60.10/24:5000 ssl crt ...'
        binds = chef_run.find_resources(:haproxy_listen)
                        .select { |r| r.name == 'keystone' }
                        .map(&:bind)
        expect(binds).to contain_exactly(
          '192.168.60.10:5000 ssl crt /etc/haproxy/certs/wildcard.pem',
          '[fc00::10]:5000 ssl crt /etc/haproxy/certs/wildcard.pem'
        )
      end

      it 'binds plain HTTP listeners (no tls) without ssl crt' do
        # glance-api is tls:false (still plain HTTP today), so no
        # ssl crt should be appended.
        binds = chef_run.find_resources(:haproxy_listen)
                        .select { |r| r.name == 'glance-api' }
                        .map(&:bind)
        expect(binds).to contain_exactly(
          '192.168.60.10:9292',
          '[fc00::10]:9292'
        )
      end

      it 'switches tls listeners to mode http with option forwardfor' do
        keystone_first = chef_run.find_resources(:haproxy_listen)
                                 .find { |r| r.name == 'keystone' }
        expect(keystone_first.mode).to eq('http')
        expect(keystone_first.option).to include('forwardfor')
      end

      it 'keeps non-tls listeners in mode tcp' do
        glance_first = chef_run.find_resources(:haproxy_listen)
                               .find { |r| r.name == 'glance-api' }
        expect(glance_first.mode).to eq('tcp')
        expect(glance_first.option).to be_nil # property unset
      end

      it 'raises the client and server timeouts on glance-api only' do
        # The first resource per name carries extra_options; the second only
        # adds the IPv6 bind.
        glance_first = chef_run.find_resources(:haproxy_listen)
                               .find { |r| r.name == 'glance-api' }
        expect(glance_first.extra_options['timeout']).to eq(['client 5m', 'server 5m'])
        expect(glance_first.extra_options['balance']).to eq('roundrobin')
        expect(glance_first.extra_options).to include('stick-table', 'tcp-request')
        %w(keystone nova-api cinder-api horizon-http).each do |name|
          listen = chef_run.find_resources(:haproxy_listen).find { |r| r.name == name }
          expect(listen.extra_options).not_to have_key('timeout')
        end
      end

      it 'logs TLS version and cipher on the listeners that terminate TLS' do
        listens = chef_run.find_resources(:haproxy_listen)
        keystone = listens.find { |r| r.name == 'keystone' }
        expect(keystone.extra_options['log-format']).to eq(
          '"%ci:%cp [%t] %ft %b/%s %Tw/%Tc/%Tt %B %ts %ac/%fc/%bc/%sc/%rc %sq/%bq %sslv %sslc %[ssl_fc_sni]"'
        )
        glance = listens.find { |r| r.name == 'glance-api' }
        expect(glance.extra_options).not_to have_key('log-format')
      end

      it 'makes horizon-http a 301 redirect to https with no backend' do
        # haproxy owns the http->https redirect in HA: mode http, the rule,
        # and no backend servers
        horizon_http = chef_run.find_resources(:haproxy_listen)
                               .find { |r| r.name == 'horizon-http' }
        expect(horizon_http.mode).to eq('http')
        expect(horizon_http.http_request).to include('redirect scheme https code 301')
        expect(horizon_http.server).to be_nil
      end

      it 'answers the VIP probe on both families from haproxy with no backend' do
        probes = chef_run.find_resources(:haproxy_listen).select { |r| r.name == 'vip_probe' }
        expect(probes.map(&:bind).flatten).to contain_exactly('192.168.60.10:9184', '[fc00::10]:9184')
        expect(probes.first.mode).to eq('http')
        expect(probes.first.http_request).to eq(
          ['return status 200 content-type "text/plain; version=0.0.4" file /etc/haproxy/vip_probe.prom']
        )
        expect(probes.first.server).to be_nil
        expect(probes.first.extra_options).to be_nil
      end

      it 'writes the probe body before the eager start renders haproxy.cfg' do
        expect(chef_run).to create_file('/etc/haproxy/vip_probe.prom').with(content: "openstack_vip_up 1\n")
        expect(chef_run.file('/etc/haproxy/vip_probe.prom')).to notify('haproxy_service[haproxy]').to(:reload)
        # haproxy reads `return ... file` at config parse, so a later file fails the first start
        names = chef_run.resource_collection.all_resources.map(&:to_s)
        probe = names.index('file[/etc/haproxy/vip_probe.prom]')
        eager = names.index('ruby_block[render haproxy.cfg + start haproxy before api calls]')
        expect(probe).to be < eager
      end

      it 'opens the VIP probe port to OSL ranges' do
        expect(chef_run).to accept_osl_firewall_port('openstack_vip_probe').with(ports: [9184], osl_only: true)
      end

      it 'rate-limits every listener per source IP with infra exempt' do
        # Default throttle: track non-exempt sources in a per-listener
        # stick-table and reject >50 conns/10s (the 2026-08-14 scanner).
        %w(keystone glance-api horizon-http).each do |name|
          listen = chef_run.find_resources(:haproxy_listen)
                           .find { |r| r.name == name }
          expect(listen.acl).to include('throttle_exempt src 10.0.0.0/8 127.0.0.0/8 140.211.0.0/16')
          expect(listen.extra_options['stick-table']).to eq('type ipv6 size 100k expire 10m store conn_rate(10s)')
          expect(listen.extra_options['tcp-request']).to eq(
            [
              'connection track-sc0 src if !throttle_exempt',
              'connection reject if { sc0_conn_rate gt 50 }',
            ]
          )
        end
      end

      it 'builds the haproxy wildcard PEM bundle' do
        expect(chef_run).to create_directory('/etc/haproxy/certs').with(
          owner: 'haproxy', group: 'haproxy', mode: '0700'
        )
        expect(chef_run).to create_certificate_manage('wildcard-haproxy').with(
          cert_path: '/etc/haproxy/certs',
          combined_file: true,
          create_subfolders: false,
          owner: 'haproxy',
          group: 'haproxy'
        )
        expect(chef_run.certificate_manage('wildcard-haproxy')).to notify('haproxy_service[haproxy]').to(:reload)
      end

      it 'starts haproxy during converge so the VIP serves before keystone calls' do
        # Eager start for fresh bootstraps, skipped once haproxy is running
        rb = chef_run.ruby_block('render haproxy.cfg + start haproxy before api calls')
        expect(rb).to notify('service[haproxy_eager_start]').to(:start).immediately
        expect(rb).to notify('service[haproxy_eager_start]').to(:enable).immediately
        expect(chef_run.service('haproxy_eager_start').service_name).to eq('haproxy')
      end

      it 'does not write the stub haproxy.cfg or the wildcard-release execute' do
        # The EL9 package preset leaves haproxy stopped, so these workarounds
        # for its demo *:5000 config are gone
        expect(chef_run.find_resources(:file).map(&:name)).not_to include('/etc/haproxy/haproxy.cfg')
        expect(chef_run.find_resources(:execute).map(&:name)).not_to include('haproxy_release_wildcards')
      end
    end
  end
end
