require 'libosctl'
require 'osctld/exceptions'

module OsCtld
  module DistConfig
    module Distributions; end
    module Helpers; end
    module Network; end

    extend OsCtl::Lib::Utils::Exception

    def self.register(distribution, klass)
      @dists ||= {}
      @dists[distribution] = klass
    end

    def self.for(distribution)
      @dists[distribution]
    end

    # @param ctrc [Container::RunConfiruration]
    # @param cmd [Symbol]
    # @param opts [Hash]
    def self.run(ctrc, cmd, **opts)
      klass = self.for(ctrc.distribution.to_sym)

      # Make sure the container's dataset is mounted
      #
      # We skip the mount if for the stop command, that way running
      # `ct stop` will not mount the container unnecessarily. Mounting also causes
      # problems when we try to work with container that has its dataset bugged,
      # e.g. when zfs mount/umount commands hang, we get stuck here for no reason.
      ctrc.mount if cmd != :stop

      d = (klass || self.for(:other)).new(ctrc)

      begin
        d.method(cmd).call(opts)
      rescue StandardError => e
        ctrc.log(:warn, "DistConfig.#{cmd} failed: #{e.message}")
        ctrc.log(:warn, denixstorify(e.backtrace).join("\n"))
        if e.is_a?(ForcedStopFailed)
          warning = 'Forced stop failed. NFS may remain disabled until the container restarts.'
          ctrc.log(:warn, warning)
          raise CommandFailed, "#{warning} Check the osctld log."
        end
        if %i[dns_resolvers unset_dns_resolvers].include?(cmd)
          raise CommandFailed, 'Unable to apply DNS resolver configuration; see osctld log'
        end
      end
    end
  end
end
