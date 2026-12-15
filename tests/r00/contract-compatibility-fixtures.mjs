// SPDX-License-Identifier: MIT

export const currentContractSetId =
  "sha256:ed9504c175588ef95b3fa8748fc698528ea12174739217d64bc9842d2aff4a49";
export const currentContractSetCanonical =
  "{\"tsfg.abi\":{\"schemaHash\":\"sha256:c76b7024c285e6482ca0f994b35a6eaf6349642117380bfbd6f010788109ad0d\",\"semver\":\"1.1.0\"},\"tsfg.bytecode\":{\"schemaHash\":\"sha256:fec456a47f509480d96f65e5c03d465c7c204d60f09630e71b19c714d4aaafa7\",\"semver\":\"0.12.0\"},\"tsfg.compiler-service\":{\"schemaHash\":\"sha256:5bae069488b608e440de05c6b1f67590f38c13e3d66a8b355eaa7cc5377c3f0f\",\"semver\":\"1.1.0\"},\"tsfg.core-ir-exchange\":{\"schemaHash\":\"sha256:f62ad55e4b8879de91097bb1a4824f076e165d1278c9a0cf1f1cf0e668c19f5c\",\"semver\":\"1.0.0\"},\"tsfg.frontend-snapshot\":{\"schemaHash\":\"sha256:0e3c00251aee18dafe09074ce50634a2f8f5e3143a03afa91d24310f4f3cdcd9\",\"semver\":\"0.10.0\"},\"tsfg.hir\":{\"schemaHash\":\"sha256:0634283a28a4d976ac32f807b4dc8eea58fd9f174077bc63442c8b309d3edcb4\",\"semver\":\"0.14.0\"},\"tsfg.module-reload\":{\"schemaHash\":\"sha256:21005e9dabd89e08a350f18c820f4991bc3d768a6d8cf6b4f5e8b71551883eed\",\"semver\":\"1.1.0\"},\"tsfg.native-patch\":{\"schemaHash\":\"sha256:4e8c2022da5ecd5e8f32eaa59b0fe4169395d85c7580cd540d9618e0dcdfd5e5\",\"semver\":\"1.1.0\"},\"tsfg.package\":{\"schemaHash\":\"sha256:4c55393f1ebe37a4207550e04a42dab36b239860d02a7c66bebb5656b1b74e8e\",\"semver\":\"1.1.0\"},\"tsfg.patch-package\":{\"schemaHash\":\"sha256:0be1acf454d9a5775c91c8d7d58a32c9ffe7f15c70101096a0cf14c3f7195ea6\",\"semver\":\"1.0.0\"},\"tsfg.r05-bytecode\":{\"schemaHash\":\"sha256:00275ea64709f40285819c9c97f9051711f73f0bbf54bb71c0e512ff269e990b\",\"semver\":\"3.1.0\"},\"tsfg.tmeta\":{\"schemaHash\":\"sha256:bb6e538c55fb7662299b30bacf88d5a54d397cc2365c65fbed0028dd85819116\",\"semver\":\"1.1.0\"}}";

/** @returns {Record<string, any>} */
export function baselineSyntheticArtifact() {
  return {
    artifactKind: "r00-synthetic-contract-artifact",
    consumer: {
      acceptsUnknownFields: true,
      optionalFields: [],
      requiredFields: ["id"],
    },
    contract: {
      change: { class: "baseline" },
      compatibility: "bidirectional",
      familyId: "r00.synthetic.compatibility",
      schemaHash: `sha256:${"a".repeat(64)}`,
      semanticRevision: "baseline",
      semver: "0.1.0",
    },
    producer: { payload: { id: "baseline" } },
    product: {
      commitOid: "1".repeat(40),
      contractSetId: currentContractSetId,
      semver: "0.1.0-dev.0",
    },
    schemaVersion: "1",
  };
}

/** @returns {Record<string, any>} */
export function candidateSyntheticArtifact() {
  return {
    artifactKind: "r00-synthetic-contract-artifact",
    consumer: {
      acceptsUnknownFields: true,
      optionalFields: ["label"],
      requiredFields: ["id"],
    },
    contract: {
      change: { class: "compatible-extension", fromSemver: "0.1.0" },
      compatibility: "bidirectional",
      familyId: "r00.synthetic.compatibility",
      schemaHash: `sha256:${"b".repeat(64)}`,
      semanticRevision: "candidate-extension",
      semver: "0.2.0",
    },
    producer: { payload: { id: "candidate", label: "optional" } },
    product: {
      commitOid: "2".repeat(40),
      contractSetId: currentContractSetId,
      semver: "0.1.0-dev.0",
    },
    schemaVersion: "1",
  };
}
