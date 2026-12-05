{ enabled, vpsadminos }:
enabled
&&
  toString vpsadminos.config.boot.kernelPackage
  == toString vpsadminos.options.boot.kernelPackage.default
&& vpsadminos.config.environment.etc ? "livepatch-regression/sentinel"
