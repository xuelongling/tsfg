// SPDX-License-Identifier: MIT

export const currentContractSetId =
  "sha256:da923c12324945369de37e7956c7992546635092a2426adb098c9b5f2e4e21c3";
export const currentContractSetCanonical =
  "{\"tsfg.abi\":{\"schemaHash\":\"sha256:83f9245411a14fbc8a6924c677ae51b23f76fe96e36b8600d6bba839ee78cb41\",\"semver\":\"1.4.0\"},\"tsfg.bytecode\":{\"schemaHash\":\"sha256:fec456a47f509480d96f65e5c03d465c7c204d60f09630e71b19c714d4aaafa7\",\"semver\":\"0.12.0\"},\"tsfg.compiler-service\":{\"schemaHash\":\"sha256:5bae069488b608e440de05c6b1f67590f38c13e3d66a8b355eaa7cc5377c3f0f\",\"semver\":\"1.1.0\"},\"tsfg.core-ir-exchange\":{\"schemaHash\":\"sha256:f62ad55e4b8879de91097bb1a4824f076e165d1278c9a0cf1f1cf0e668c19f5c\",\"semver\":\"1.0.0\"},\"tsfg.frontend-snapshot\":{\"schemaHash\":\"sha256:0e3c00251aee18dafe09074ce50634a2f8f5e3143a03afa91d24310f4f3cdcd9\",\"semver\":\"0.10.0\"},\"tsfg.hir\":{\"schemaHash\":\"sha256:e9bb96850052241521904f7c64184e078a73ef808ef2527c60e8bde92a0e7cb5\",\"semver\":\"0.15.0\"},\"tsfg.module-reload\":{\"schemaHash\":\"sha256:21005e9dabd89e08a350f18c820f4991bc3d768a6d8cf6b4f5e8b71551883eed\",\"semver\":\"1.1.0\"},\"tsfg.native-patch\":{\"schemaHash\":\"sha256:46cd1fcad1780111f77c6fa15e50283ccc837fb9d89fbcf0e1a571735faa0bcd\",\"semver\":\"1.3.0\"},\"tsfg.package\":{\"schemaHash\":\"sha256:eb9850249c63dfde5d148beb4b7846cbfead998c427ef4ce5455fd46693c824e\",\"semver\":\"1.3.0\"},\"tsfg.patch-package\":{\"schemaHash\":\"sha256:0be1acf454d9a5775c91c8d7d58a32c9ffe7f15c70101096a0cf14c3f7195ea6\",\"semver\":\"1.0.0\"},\"tsfg.r05-bytecode\":{\"schemaHash\":\"sha256:00275ea64709f40285819c9c97f9051711f73f0bbf54bb71c0e512ff269e990b\",\"semver\":\"3.1.0\"},\"tsfg.tmeta\":{\"schemaHash\":\"sha256:3c11359a9a7fe8fe428fa943161217fd7030d13884d26bfd7068ac79c0ceff92\",\"semver\":\"1.4.0\"}}";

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
