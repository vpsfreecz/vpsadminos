# Published runtime input. This pin does not participate in producer identity.
{
  schemaVersion = 1;
  variants = [
    {
      canonical = {
        moduleName = "lp_612113_1_c7a5b8bcc826";
        inputDigest = "c7a5b8bcc826a71006135b2e8dab0c3e7944cdb03b5d7b4e3a69c2866ac9e5da";
        targetId = "configured-6-12-113-94a59bbed3e8";
        manifestSha256 = "62659c34672bd07f22c5d28cc1705305db203af86105340f694be8ac45ea451a";
        moduleSha256 = "1ed64e9a22979939ca5fbef57706ac735c20e6750564f463a274ae6cdfc9b0aa";
        buildIdHex = "040000001400000003000000474e5500c7518918e9c5dc3d0d1700307bf147e6f810d970";
      };
      artifact = {
        producer = "/nix/store/mgwk91h5w92qpwmwlfs4a2aixqqqh351-lp_612113_1_4e10860a4326-1";
        deriver = "/nix/store/v897k3kk4frl09qyllq3z1ldcix0v2n4-lp_612113_1_4e10860a4326-1.drv";
        narUrl = "https://cache.vpsadminos.org/nar/mgwk91h5w92qpwmwlfs4a2aixqqqh351-1615dl9438mbdhxav21paar2mh0bjfb256pxksgp9hdv3ig7y9k1.nar";
        narSha256 = "61267f5e1cbbc1749f9efd9a2296930bc02ab2523788ad3a6caba241126d2598";
        narSize = 80565560;
        moduleName = "lp_612113_1_4e10860a4326";
        installPath = "lib/modules/6.12.113/extra/lp_612113_1_4e10860a4326.ko";
        inputDigest = "4e10860a4326ea746c7dd960615f9b460f3e29f7d3eb6561c64b9943d7d58881";
        producerDigest = "c5cf625ae2c00d8c8c950e8c37eb1e513dc4a128f30ff1a0aae4bab38a361566";
        kpatchBuild = "/nix/store/v7h402m5sr08yv463717r5mx6hgkkn3v-kpatch-build";
        moduleSha256 = "4ea58f208397edf632a0f727a6b9fdda3f2c5ed2ea1666e24898209d7d4bf48f";
        manifestSha256 = "0699a7135ef217fd8f4e7e7da0c530b42149b970018bc479e886890ce2996d45";
        inspectionSha256 = "981fc50a178532e994dc041f2b73a76bad92e7fa29a289f9e927fdf98498d60e";
        closureSha256 = "0e06d7d8723c4044ce49fdc5f783a69083ae1020a887493dadb59d0a9e9ccfe9";
        buildIdHex = "040000001400000003000000474e5500d079273918b554940165c8560ba112015afb004e";
        buildIdSha256 = "0d8cfba7f75a26757b274752c6151b477fa28f25a8e6bdab7a932bb6f86abb07";
      };
      equivalence = {
        scope = "exact-release-1-filter-object-builder-change";
        reference = "os/livepatches/6.12.113#release-1-compatibility";
        elfSectionComparisonSha256 = "7a4ac53fec54a97bdaa21bd4a704faf427347f530f6c92aaa00e1042266ee2f7";
      };
      acceptedBoots = [
        {
          kernelImage = "/nix/store/4k5kg0x1msvl4kffpr2g7cidpnwbnkhk-linux-6.12.113/bzImage";
          kernelImageSha256 = "3a7b31f30056af78a4a567d380f36e9d674fc3a48097db6a21e01bc6e39689ba";
          kernelNotesSha256 = "9eaee5ea5e5544e6132fa275cdb07ebdb072cbef6755b11ec50c8ed71b0800ba";
          sourceRevision = "252b80dfdb4bced0713e8423ef7ba3d5600d05dd";
          nixpkgsRevision = "8c259fc0dd1f3ccc1aaf4f9156ab16b7328b5a4f";
        }
      ];
    }
  ];
}
