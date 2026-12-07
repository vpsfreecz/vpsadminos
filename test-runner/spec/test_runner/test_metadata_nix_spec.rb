# frozen_string_literal: true

require 'spec_helper'
require 'open3'

RSpec.describe TestRunner::TestList do
  it 'validates the parent rank and exports ordinary and template metadata without script inheritance' do
    nixpkgs = ENV.fetch('TEST_RUNNER_NIXPKGS_PATH')
    expression = <<~NIX
      let
        make = attrs: (import #{REPO_ROOT}/tests/make-test.nix (_: {
          name = "cost-fixture";
          description = "Scheduling metadata fixture";
          machines = {};
          testScript = "";
        } // attrs) { pkgs = #{nixpkgs}; system = "x86_64-linux"; }).config;
        library = import #{REPO_ROOT}/test-runner/nix/lib.nix {
          pkgs = #{nixpkgs}; system = "x86_64-linux";
        };
        single = config: library.testMeta {
          type = "single"; testArgs = {}; test.config = config;
        };
        template = config: library.testMeta {
          type = "template"; template = "fixture"; templateArgs = {}; test.config = config;
        };
      in {
        default = (single (make {})).schedulingCost;
        configured = single (make { schedulingCost = 50; });
        template = (template (make { schedulingCost = 5; })).schedulingCost;
        legacy = (template (builtins.removeAttrs (make {}) [ "schedulingCost" ])).schedulingCost;
        invalid = map (cost: (builtins.tryEval (make { schedulingCost = cost; }).schedulingCost).success)
          [ null 0 (-1) 1.5 "20" true ];
      }
    NIX
    output, error, status = Open3.capture3('nix-instantiate', '--eval', '--strict', '--json', '--expr', expression)

    expect(status.success?).to be(true), error
    metadata = JSON.parse(output)
    expect(metadata).to include('default' => 10, 'template' => 5, 'legacy' => 10)
    expect(metadata.fetch('configured').fetch('schedulingCost')).to eq(50)
    expect(metadata.fetch('configured').fetch('testScripts').fetch('default')).not_to have_key('schedulingCost')
    expect(metadata.fetch('invalid')).to eq([false] * 6)
  end
end
