# frozen_string_literal: true

require 'spec_helper'
require 'libosctl/sys'

RSpec.describe OsCtl::Lib::Sys do
  subject(:sys) { described_class.new }

  describe '#fork_in_pid_namespace' do
    it 'refuses a create-only Ruby without touching the caller IO' do
      native = Module.new do
        def self.fork_pid_namespace; end
      end
      stub_const('OsCtl::Lib::Native', native)
      io = instance_double(File)
      allow(io).to receive(:fileno).and_return(42)

      expect(sys.fork_pid_namespace_supported?).to be(true)
      expect(sys.fork_in_pid_namespace_supported?).to be(false)
      expect { sys.fork_in_pid_namespace(io) }.to raise_error(NotImplementedError, /PID namespace entry/)
      expect(io).not_to have_received(:fileno)
    end

    it 'passes the pinned FD and block without closing caller IO' do
      native = Module.new do
        def self.fork_in_pid_namespace(fd)
          raise 'wrong fd' unless fd == 42

          block_given? ? yield : 123
        end
      end
      stub_const('OsCtl::Lib::Native', native)
      io = instance_double(File, fileno: 42)
      allow(io).to receive(:close)

      expect(sys.fork_in_pid_namespace_supported?).to be(true)
      expect(sys.fork_pid_namespace_supported?).to be(false)
      expect(sys.fork_in_pid_namespace(io)).to eq(123)
      expect(sys.fork_in_pid_namespace(io) { :block_result }).to eq(:block_result)
      expect(io).not_to have_received(:close)
    end

    it 'preserves native errors and caller descriptor ownership' do
      native = Module.new do
        def self.fork_in_pid_namespace(_fd)
          raise Errno::EBADF
        end
      end
      stub_const('OsCtl::Lib::Native', native)
      io = instance_double(File, fileno: 42)
      allow(io).to receive(:close)
      expect { sys.fork_in_pid_namespace(io) }.to raise_error(Errno::EBADF)
      expect(io).not_to have_received(:close)
    end
  end

  describe '#fork_pid_namespace' do
    it 'keeps the operation unavailable without a matching Ruby entry' do
      native = Module.new do
        def self.unshare(_flags); end
      end
      stub_const('OsCtl::Lib::Native', native)

      expect(sys.fork_pid_namespace_supported?).to be(false)
      expect { sys.fork_pid_namespace }.to raise_error(NotImplementedError, /PID namespace fork/)
      expect(sys.unshare_ns(0)).to be_nil
    end

    it 'forwards the block and the parent or child result to the native operation' do
      native = Module.new do
        def self.fork_pid_namespace
          block_given? ? yield : 123
        end
      end
      stub_const('OsCtl::Lib::Native', native)
      block_calls = 0

      expect(sys.fork_pid_namespace_supported?).to be(true)
      expect(sys.fork_pid_namespace).to eq(123)
      result = sys.fork_pid_namespace do
        block_calls += 1
        nil
      end
      expect(result).to be_nil
      expect(block_calls).to eq(1)
    end
  end

  def invoke(method_name, positional_args, keyword_args)
    if keyword_args.empty?
      sys.public_send(method_name, *positional_args)
    else
      sys.public_send(method_name, *positional_args, **keyword_args)
    end
  end

  shared_examples 'simple Int wrapper' do |method_name, callee, positional_args, keyword_args, expected_args|
    it "delegates #{method_name} and raises on failure" do
      allow(described_class::Int).to receive(callee).with(*expected_args).and_return(0, -1)

      expect(invoke(method_name, positional_args, keyword_args)).to eq(0)

      allow(Fiddle).to receive(:last_error).and_return(Errno::EPERM::Errno)

      expect do
        invoke(method_name, positional_args, keyword_args)
      end.to raise_error(SystemCallError)
    end
  end

  it_behaves_like 'simple Int wrapper',
                  :setresuid, :setresuid,
                  [1000, 1001, 1002], {},
                  [1000, 1001, 1002]

  it_behaves_like 'simple Int wrapper',
                  :setresgid, :setresgid,
                  [1000, 1001, 1002], {},
                  [1000, 1001, 1002]

  it 'makes an adopted hierarchy recursively private' do
    allow(described_class::Int).to receive(:mount).with(
      'none', '/run/osctl/cgroup', 0, described_class::MS_REC | described_class::MS_PRIVATE, 0
    ).and_return(0)

    expect(sys.make_rprivate('/run/osctl/cgroup')).to eq(0)
  end

  it 'opens the actual kernel owner of a network namespace with CLOEXEC' do
    File.open('/proc/self/ns/net') do |network|
      owner = sys.namespace_userns(network)
      expect(owner.close_on_exec?).to be(true)
      expect(owner.stat.ino).to eq(File.stat('/proc/self/ns/user').ino)
      expect(owner.stat.dev).to eq(File.stat('/proc/self/ns/user').dev)
    ensure
      owner&.close
    end
  end

  it 'opens pidfds and reports whether the process is still alive' do
    pidfd = instance_double(IO)
    allow(described_class::Int).to receive(:pidfd_open).with(123, 0).and_return(7)
    allow(IO).to receive(:for_fd).with(7, autoclose: true).and_return(pidfd)
    allow(pidfd).to receive(:wait_readable).with(0).and_return(nil, pidfd)

    expect(sys.pidfd_open(123)).to be(pidfd)
    expect(sys.pidfd_alive?(pidfd)).to be(true)
    expect(sys.pidfd_alive?(pidfd)).to be(false)
  end

  it 'raises when pidfd_open fails' do
    allow(described_class::Int).to receive(:pidfd_open).with(123, 0).and_return(-1)
    allow(Fiddle).to receive(:last_error).and_return(Errno::ESRCH::Errno)

    expect { sys.pidfd_open(123) }.to raise_error(SystemCallError)
  end

  it 'opens proc magic links relative to a retained directory' do
    dir = instance_double(File, fileno: 9)
    opened = instance_double(IO)
    allow(described_class::Int).to receive(:openat)
      .with(9, 'ns/mnt', File::RDONLY | described_class::O_CLOEXEC, 0)
      .and_return(12)
    allow(IO).to receive(:for_fd).with(12, autoclose: true).and_return(opened)
    allow(opened).to receive(:close_on_exec=).with(true)

    expect(sys.openat_io(dir, 'ns/mnt')).to be(opened)
    expect(opened).to have_received(:close_on_exec=).with(true)
  end

  it 'rejects escaping relative paths before calling openat' do
    dir = instance_double(File, fileno: 9)
    allow(described_class::Int).to receive(:openat)

    expect { sys.openat_io(dir, '../root') }
      .to raise_error(ArgumentError, /safe relative path/)
    expect(described_class::Int).not_to have_received(:openat)
  end

  it 'opens relative paths beneath a held directory without symlink traversal' do
    dir = instance_double(File, fileno: 9)
    opened = instance_double(IO)
    how = [
      File::RDONLY | described_class::O_CLOEXEC | described_class::O_DIRECTORY,
      0,
      described_class::RESOLVE_BENEATH |
        described_class::RESOLVE_NO_MAGICLINKS |
        described_class::RESOLVE_NO_SYMLINKS
    ].pack('Q<Q<Q<')

    allow(described_class::Int).to receive(:syscall)
      .with(described_class::SYS_OPENAT2, 9, 'srv/root', how, how.bytesize)
      .and_return(12)
    allow(IO).to receive(:for_fd).with(12, autoclose: true).and_return(opened)
    allow(opened).to receive(:close_on_exec=).with(true)

    expect(sys.open_beneath(dir, 'srv/root')).to be(opened)
    expect(opened).to have_received(:close_on_exec=).with(true)
  end

  it 'rejects absolute paths before calling openat2' do
    dir = instance_double(File, fileno: 9)
    allow(described_class::Int).to receive(:syscall)

    expect { sys.open_beneath(dir, '/srv/root') }
      .to raise_error(ArgumentError, /relative path/)
    expect(described_class::Int).not_to have_received(:syscall)
  end

  it 'opens a real directory and rejects symlinks and parent escape' do
    Dir.mktmpdir('libosctl-open-beneath') do |root|
      Dir.mkdir(File.join(root, 'child'))
      File.symlink('child', File.join(root, 'link'))

      File.open(root) do |dir|
        opened = sys.open_beneath(dir, 'child')

        begin
          expect(opened.stat.ino).to eq(File.stat(File.join(root, 'child')).ino)
          expect(opened.close_on_exec?).to be(true)
          expect { sys.open_beneath(dir, 'link') }.to raise_error(Errno::ELOOP)
          expect { sys.open_beneath(dir, '..') }.to raise_error(Errno::EXDEV)
        ensure
          opened.close
        end
      end
    end
  end

  it_behaves_like 'simple Int wrapper',
                  :move_mount, :mount,
                  ['/src', '/dst'], {},
                  ['/src', '/dst', 0, described_class::MS_MGC_VAL | described_class::MS_MOVE, 0]

  it_behaves_like 'simple Int wrapper',
                  :bind_mount, :mount,
                  ['/src', '/dst'], {},
                  ['/src', '/dst', 0, described_class::MS_MGC_VAL | described_class::MS_BIND, 0]

  it 'bind-mounts read-only using a bind followed by a remount' do
    allow(described_class::Int).to receive(:mount).and_return(0)

    expect(sys.bind_mount_readonly('/src', '/dst')).to eq(0)

    expect(described_class::Int).to have_received(:mount)
      .with('/src', '/dst', 0, described_class::MS_MGC_VAL | described_class::MS_BIND, 0)
      .ordered
    expect(described_class::Int).to have_received(:mount)
      .with(
        'none',
        '/dst',
        0,
        described_class::MS_MGC_VAL | described_class::MS_BIND | described_class::MS_REMOUNT | described_class::MS_RDONLY,
        0
      )
      .ordered
  end

  it_behaves_like 'simple Int wrapper',
                  :rbind_mount, :mount,
                  ['/src', '/dst'], {},
                  ['/src', '/dst', 0, described_class::MS_MGC_VAL | described_class::MS_BIND | described_class::MS_REC, 0]

  it_behaves_like 'simple Int wrapper',
                  :mount_tmpfs, :mount,
                  ['/mnt'], { name: 'tmpfs-name', flags: described_class::MS_NODEV, options: 'size=64m' },
                  ['tmpfs-name', '/mnt', 'tmpfs', described_class::MS_NODEV, 'size=64m']

  it_behaves_like 'simple Int wrapper',
                  :mount_proc, :mount,
                  ['/proc'], {},
                  ['none', '/proc', 'proc', described_class::MS_MGC_VAL, 0]

  it_behaves_like 'simple Int wrapper',
                  :make_shared, :mount,
                  ['/mnt'], {},
                  ['none', '/mnt', 0, described_class::MS_SHARED, 0]

  it_behaves_like 'simple Int wrapper',
                  :make_rshared, :mount,
                  ['/mnt'], {},
                  ['none', '/mnt', 0, described_class::MS_REC | described_class::MS_SHARED, 0]

  it_behaves_like 'simple Int wrapper',
                  :make_slave, :mount,
                  ['/mnt'], {},
                  ['none', '/mnt', 0, described_class::MS_SLAVE, 0]

  it_behaves_like 'simple Int wrapper',
                  :make_rslave, :mount,
                  ['/mnt'], {},
                  ['none', '/mnt', 0, described_class::MS_REC | described_class::MS_SLAVE, 0]

  it_behaves_like 'simple Int wrapper',
                  :unmount, :umount2,
                  ['/mnt'], {},
                  ['/mnt', 0]

  it_behaves_like 'simple Int wrapper',
                  :unmount_lazy, :umount2,
                  ['/mnt'], {},
                  ['/mnt', described_class::Int::MNT_DETACH]

  it_behaves_like 'simple Int wrapper',
                  :chroot, :chroot,
                  ['/newroot'], {},
                  ['/newroot']

  it 'sets a namespace from a path and closes the file descriptor on success' do
    original_open = File.method(:open)
    io = nil
    fd = nil

    allow(File).to receive(:open).with('/proc/123/ns/mnt') do |&block|
      original_open.call(File::NULL) do |file|
        io = file
        fd = file.fileno
        block.call(file)
      end
    end
    allow(OsCtl::Lib::Native).to receive(:setns)

    expect(sys.setns_path('/proc/123/ns/mnt', described_class::CLONE_NEWNS)).to be_nil
    expect(OsCtl::Lib::Native).to have_received(:setns).with(fd, described_class::CLONE_NEWNS)
    expect(io).to be_closed
  end

  it 'closes the namespace file descriptor even when setns fails' do
    original_open = File.method(:open)
    io = nil
    fd = nil

    allow(File).to receive(:open).with('/proc/123/ns/mnt') do |&block|
      original_open.call(File::NULL) do |file|
        io = file
        fd = file.fileno
        block.call(file)
      end
    end
    allow(OsCtl::Lib::Native).to receive(:setns).and_raise(Errno::EINVAL)

    expect do
      sys.setns_path('/proc/123/ns/mnt', 0)
    end.to raise_error(Errno::EINVAL)

    expect(OsCtl::Lib::Native).to have_received(:setns).with(fd, 0)
    expect(io).to be_closed
  end

  it 'delegates setns_io to Native.setns' do
    io = instance_double(File, fileno: 7)

    allow(OsCtl::Lib::Native).to receive(:setns).with(7, described_class::CLONE_NEWNET)

    expect(sys.setns_io(io, described_class::CLONE_NEWNET)).to be_nil
  end

  it 'delegates unshare_ns to Native.unshare' do
    allow(OsCtl::Lib::Native).to receive(:unshare).with(described_class::CLONE_NEWIPC)

    expect(sys.unshare_ns(described_class::CLONE_NEWIPC)).to be_nil
  end

  it 'creates a syslog namespace with klogctl followed by unshare' do
    allow(described_class::Int).to receive(:klogctl).with(11, 'demo', 4).and_return(0)
    allow(described_class::Int).to receive(:unshare).with(0).and_return(0)

    expect(sys.create_syslogns('demo')).to eq(0)
    expect(described_class::Int).to have_received(:klogctl).with(11, 'demo', 4).ordered
    expect(described_class::Int).to have_received(:unshare).with(0).ordered
  end

  it 'rejects overlong syslog namespace tags' do
    expect do
      sys.create_syslogns('x' * (described_class::SYSLOGNS_MAX_TAG_BYTESIZE + 1))
    end.to raise_error(ArgumentError, /at most #{described_class::SYSLOGNS_MAX_TAG_BYTESIZE} bytes/)
  end

  it 'raises when creating a syslog namespace fails' do
    allow(described_class::Int).to receive(:klogctl).with(11, 'demo', 4).and_return(0)
    allow(described_class::Int).to receive(:unshare).with(0).and_return(-1)
    allow(Fiddle).to receive(:last_error).and_return(Errno::EPERM::Errno)

    expect { sys.create_syslogns('demo') }.to raise_error(SystemCallError)
  end

  it 'attaches to the syslog namespace of a process' do
    sys_class = Class.new(described_class) do
      attr_reader :setns_args

      def setns_path(path, nstype)
        @setns_args = [path, nstype]
      end
    end

    sys_instance = sys_class.new
    sys_instance.attach_syslogns(4321)

    expect(sys_instance.setns_args).to eq(['/proc/4321/ns/syslog', 0])
  end

  it 'syncs the filesystem using a tempfile-backed file descriptor and cleans it up' do
    tempfile = instance_double(Tempfile, fileno: 7, close: nil, unlink: nil)

    allow(Tempfile).to receive(:new).with('.syncfs', '/mnt').and_return(tempfile)
    allow(described_class::Int).to receive(:syncfs).with(7).and_return(0)

    expect(sys.syncfs('/mnt')).to eq(0)
    expect(tempfile).to have_received(:close)
    expect(tempfile).to have_received(:unlink)
  end

  it 'cleans up the tempfile when syncfs fails' do
    tempfile = instance_double(Tempfile, fileno: 7, close: nil, unlink: nil)

    allow(Tempfile).to receive(:new).with('.syncfs', '/mnt').and_return(tempfile)
    allow(described_class::Int).to receive(:syncfs).with(7).and_return(-1)
    allow(Fiddle).to receive(:last_error).and_return(Errno::EIO::Errno)

    expect { sys.syncfs('/mnt') }.to raise_error(SystemCallError)
    expect(tempfile).to have_received(:close)
    expect(tempfile).to have_received(:unlink)
  end
end
