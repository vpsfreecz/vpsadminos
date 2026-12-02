# Generic templates bind the guest's intact canonical documents before workloads.
{ qualification, rubyJson }:
''
  require 'digest'

  EXPECTED_QUALIFICATION = ${rubyJson qualification}

  def qualification_context
    plan_json = machine.succeeds('cat /etc/livepatch-qualification/plan.json')[1]
    capture_json = machine.succeeds('cat /etc/livepatch-qualification/capture.json')[1]
    bindings = EXPECTED_QUALIFICATION.fetch('bindings')
    raise 'canonical plan bytes do not match qualification' unless
      Digest::SHA256.hexdigest(plan_json) == bindings.fetch('planSha256')
    raise 'canonical capture bytes do not match qualification' unless
      Digest::SHA256.hexdigest(capture_json) == bindings.fetch('captureSha256')
    raise 'template row does not match qualification' unless ROW == EXPECTED_QUALIFICATION.fetch('row')

    EXPECTED_QUALIFICATION
  end
''
