import { module, test } from "qunit";
import {
  buildConceptForest,
  computeIcicleLayout,
} from "discourse/plugins/discourse-ai/discourse/lib/concept-hierarchy";

module("Discourse AI | Unit | Lib | concept-hierarchy", function () {
  test("buildConceptForest computes depths, rollups, inversions, wrappers, and health stats", function (assert) {
    const nodes = [
      {
        id: 1,
        name: "Docker Hosting",
        status: "active",
        parent_id: null,
        topics_count: 50,
        posts_count: 0,
        aliases: [],
      },
      {
        id: 2,
        name: "Hosting Costs",
        status: "active",
        parent_id: 1,
        topics_count: 20,
        posts_count: 0,
        aliases: [],
      },
      {
        id: 3,
        name: "Platform Migration",
        status: "active",
        parent_id: 2,
        topics_count: 200,
        posts_count: 0,
        aliases: [],
      },
      {
        id: 4,
        name: "Taxonomy",
        status: "active",
        parent_id: 3,
        topics_count: 30,
        posts_count: 0,
        aliases: [],
      },
      {
        id: 5,
        name: "Deep Leaf",
        status: "candidate",
        parent_id: 4,
        topics_count: 5,
        posts_count: 0,
        aliases: [],
      },
      {
        id: 6,
        name: "Standalone",
        status: "active",
        parent_id: null,
        topics_count: 10,
        posts_count: 0,
        aliases: [],
      },
    ];

    const forest = buildConceptForest(nodes);

    assert.strictEqual(forest.roots.length, 2, "identifies 2 roots");
    assert.strictEqual(
      forest.byId.get(1).totalTopics,
      305,
      "rolls up subtree topics"
    );
    assert.strictEqual(
      forest.byId.get(1).descendantCount,
      4,
      "counts descendants"
    );
    assert.true(forest.byId.get(5).isDeep, "flags L5 node as deep");
    assert.false(forest.byId.get(4).isDeep, "does not flag L4 node as deep");
    assert.true(
      forest.byId.get(3).isTopicInversion,
      "flags child with >= 25 topics and >= 2x parent as topic inversion"
    );
    assert.strictEqual(
      forest.byId.get(3).inversionRatio,
      10,
      "computes inversion ratio"
    );
    assert.true(
      forest.byId.get(2).isHollowWrapper,
      "flags 1-child pass-through chain"
    );
    assert.true(
      forest.byId.get(6).isStandalone,
      "flags unparented leaf as standalone"
    );

    assert.strictEqual(forest.stats.maxLevels, 5, "reports max levels");
    assert.strictEqual(forest.stats.deepCount, 1, "counts deep concepts");
    assert.strictEqual(
      forest.stats.inversionCount,
      1,
      "counts topic inversions"
    );
    assert.strictEqual(
      forest.stats.deepBranchRootsCount,
      1,
      "counts branches reaching L5+"
    );
    assert.strictEqual(
      forest.stats.standaloneCount,
      1,
      "counts standalone roots"
    );
    assert.strictEqual(
      forest.stats.depthHistogram.length,
      5,
      "builds 5-level histogram"
    );
  });

  test("buildConceptForest handles orphan parent_ids and cycles safely", function (assert) {
    const nodes = [
      {
        id: 10,
        name: "Orphan",
        status: "active",
        parent_id: 999,
        topics_count: 2,
      },
      {
        id: 20,
        name: "Cycle A",
        status: "active",
        parent_id: 21,
        topics_count: 1,
      },
      {
        id: 21,
        name: "Cycle B",
        status: "active",
        parent_id: 20,
        topics_count: 1,
      },
    ];

    const forest = buildConceptForest(nodes);

    assert.strictEqual(
      forest.allNodes.length,
      3,
      "preserves all nodes without infinite recursion"
    );
    assert.strictEqual(
      forest.byId.get(10).depth,
      0,
      "treats missing parent as root"
    );
  });

  test("computeIcicleLayout computes columns, L5 threshold line, footer summary, and zoom", function (assert) {
    const nodes = [
      {
        id: 1,
        name: "Root",
        status: "active",
        parent_id: null,
        topics_count: 10,
      },
      { id: 2, name: "L2", status: "active", parent_id: 1, topics_count: 10 },
      { id: 3, name: "L3", status: "active", parent_id: 2, topics_count: 10 },
      { id: 4, name: "L4", status: "active", parent_id: 3, topics_count: 10 },
      { id: 5, name: "L5", status: "active", parent_id: 4, topics_count: 10 },
      {
        id: 6,
        name: "Flat",
        status: "active",
        parent_id: null,
        topics_count: 4,
      },
    ];

    const forest = buildConceptForest(nodes);
    const full = computeIcicleLayout(forest.roots, { scope: "all" });

    assert.strictEqual(
      full.columns.length,
      5,
      "creates one column per depth level"
    );
    assert.true(
      full.thresholdX > 0,
      "places deep-nesting threshold line before L5"
    );
    assert.strictEqual(
      full.footerMeta.standaloneCount,
      1,
      "groups standalone concepts into footer summary"
    );

    const zoomed = computeIcicleLayout(forest.roots, {
      focusNode: forest.byId.get(3),
    });
    assert.strictEqual(
      zoomed.columns.length,
      3,
      "re-anchors columns to L3-L5 when zoomed"
    );
    assert.strictEqual(
      zoomed.columns[0].level,
      3,
      "starts zoomed columns at focused level"
    );
    assert.strictEqual(
      zoomed.footerMeta,
      null,
      "omits root footer summary when zoomed"
    );
  });
});
