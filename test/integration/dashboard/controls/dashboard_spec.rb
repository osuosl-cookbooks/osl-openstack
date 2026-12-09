require 'shellwords'

require_controls 'osuosl-baseline' do
  control 'ssl-baseline'
end unless input('skip_ssl_baseline')

haproxy_tls = input('haproxy_tls')

control 'openstack-dashboard' do
  # uWSGI (httpd_t) keeps stevedore's cache in httpd's cache dir
  { 'horizon' => 'horizon' }.each do |app, user|
    describe directory("/var/cache/httpd/osuosl-#{app}") do
      its('owner') { should eq user }
      its('selinux_label') { should match /:httpd_cache_t:/ }
    end
  end

  describe package 'osuosl-openstack-horizon' do
    it { should be_installed }
  end

  # httpd serves /static and proxies the rest to horizon-uwsgi's socket
  describe service 'horizon-uwsgi' do
    it { should be_enabled }
    it { should be_running }
  end

  describe file '/run/horizon/uwsgi.sock' do
    it { should be_socket }
    its('owner') { should eq 'horizon' }
    its('group') { should eq 'apache' }
  end

  describe file '/opt/openstack/horizon/lib/python3.9/site-packages/openstack_dashboard/local/local_settings.py' do
    its('link_path') { should eq '/etc/horizon/local_settings.py' }
  end

  # horizon sets COMPRESS_OUTPUT_DIR = 'dashboard' instead of django-compressor's CACHE
  describe file '/var/www/horizon/static/dashboard/manifest.json' do
    it { should exist }
  end

  # Written after compress; a version other than the installed RPM would rebuild on every run
  describe file '/var/lib/osl-openstack/horizon-assets' do
    its('content.strip') { should eq command("rpm -q --qf '%{EPOCH}:%{VERSION}-%{RELEASE}' osuosl-openstack-horizon").stdout.strip }
  end

  describe command 'find /var/www/horizon/static/dashboard/css -name "output.*.css" -print -quit' do
    its('stdout') { should_not be_empty }
  end

  %w(80 443).each do |p|
    describe port(p) do
      it { should be_listening }
      its('protocols') { should include 'tcp' }
    end
  end

  describe http(
    'http://127.0.0.1:80',
    headers: { 'Host' => 'controller1.testing.osuosl.org' }
  ) do
    its('status') { should cmp 301 }
    its('headers.location') { should cmp 'https://controller.testing.osuosl.org/' }
  end

  # Same vhost, but server-status is exempt from the redirect so apache_exporter can read it.
  describe http(
    'http://127.0.0.1:80/server-status?auto',
    headers: { 'Host' => 'controller1.testing.osuosl.org' }
  ) do
    its('status') { should cmp 200 }
    its('body') { should match /^Total Accesses: \d+$/ }
  end

  # Only Apache on a single controller serves TLS on 127.0.0.1; in HA
  # haproxy serves it on the VIP
  unless haproxy_tls
    describe http(
      'https://127.0.0.1:443',
      headers: { 'Host' => 'controller1.testing.osuosl.org' },
      ssl_verify: false
    ) do
      its('status') { should cmp 301 }
      its('headers.location') { should cmp 'https://controller.testing.osuosl.org/' }
    end
  end

  describe http(
    'http://127.0.0.1:80',
    headers: { 'Host' => 'controller.testing.osuosl.org' }
  ) do
    its('status') { should cmp 301 }
    its('headers.location') { should cmp 'https://controller.testing.osuosl.org/' }
  end

  unless haproxy_tls
    describe http(
      'https://127.0.0.1:443/auth/login/',
      headers: { 'Host' => 'controller.testing.osuosl.org' },
      ssl_verify: false
    ) do
      its('status') { should cmp 200 }
    end
  end

  describe file '/etc/httpd/conf.d/openstack-dashboard.conf' do
    it { should_not exist }
  end

  describe command 'systemctl cat httpd' do
    its('stdout') { should_not match /collectstatic/ }
  end

  describe file '/etc/horizon/local_settings.py' do
    its('content') { should match(/^SECRET_KEY = '-#45g2\*o=8mhe\(10if%\*65@g#z0r#r7m__w6kwq8s9@n%12a11'$/) }
    its('content') { should match(%r{^OPENSTACK_KEYSTONE_URL = "https://controller\.testing\.osuosl\.org:5000/"$}) }
    its('content') { should match(/'BACKEND': 'django.core.cache.backends.memcached.MemcachedCache',/) }
    its('content') { should match(/'LOCATION': \[\n\s*'controller.testing.osuosl.org:11211',/) }
    its('content') { should match(/LAUNCH_INSTANCE_DEFAULTS = {\n  'create_volume': False,\n}/) }
  end

  describe apache_conf('/etc/httpd/sites-enabled/horizon.conf') do
    its('ServerName') { should include 'controller.testing.osuosl.org' }
  end

  # Horizon login through local TLS via --resolve; in HA the ha profile's
  # keystone-via-vip control probes through haproxy instead
  unless haproxy_tls
    resolve = '--resolve controller.testing.osuosl.org:443:127.0.0.1'
    jar = '/tmp/horizon-login-cookies.txt'
    url = 'https://controller.testing.osuosl.org/auth/login/'

    # Fetch the CSRF cookie, then log in with it. One bash -c, since kitchen's sudo
    # only elevates the first command of `a && b` and root's 0600 jar hid the token.
    horizon_command = 'bash -c ' + Shellwords.escape(
      "rm -f #{jar} && curl -so /dev/null -k -c #{jar} -b #{jar} #{resolve} #{url} && " \
      "token=$(grep csrftoken #{jar} | cut -f7) && " \
      "curl -H \"Referer:#{url}\" -k -c #{jar} -b #{jar} " \
      "-d \"login=admin&password=admin&csrfmiddlewaretoken=${token}\" -v #{resolve} #{url} 2>&1"
    )

    describe command(horizon_command) do
      its('stdout') { should match(/subject:.*CN=\*.testing.osuosl.org/) }
      its('stdout') { should match(/< HTTP.*200 OK/) }
      its('stdout') { should_not match(/CSRF verification failed. Request aborted./) }
    end
  end
end

control 'dashboard-nrpe-http' do
  title 'apache check_http points at the apache listen IP'
  desc <<~DESC
    osl-openstack::dashboard pulls in osl-nrpe::check_http and overrides the
    check's target to openstack_local_api_endpoint - the per-host backend IP
    apache binds in HA, or the node's primary address on a single-controller
    deploy. Before this wiring the dashboard node had no check_http.cfg at
    all, so its presence (with a real -I address and the redirect-friendly
    accepted codes) confirms the override path is in place.
  DESC

  plugin_dir = '/usr/lib64/nagios/plugins'

  describe file('/etc/nagios/nrpe.d/check_http.cfg') do
    it { should exist }
    its('content') { should include "command[check_http]=#{plugin_dir}/check_http" }
    its('content') { should match(/-I \d{1,3}(\.\d{1,3}){3}\b/) }
    its('content') { should match(/-e 200,301,302,308/) }
  end
end
