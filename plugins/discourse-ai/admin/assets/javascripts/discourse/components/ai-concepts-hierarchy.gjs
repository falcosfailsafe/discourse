import Component from "@glimmer/component";
import { tracked } from "@glimmer/tracking";
import { concat, fn, hash } from "@ember/helper";
import { on } from "@ember/modifier";
import { action } from "@ember/object";
import { LinkTo } from "@ember/routing";
import { service } from "@ember/service";
import { trustHTML } from "@ember/template";
import { ajax } from "discourse/lib/ajax";
import { popupAjaxError } from "discourse/lib/ajax-error";
import DButton from "discourse/ui-kit/d-button";
import dIcon from "discourse/ui-kit/helpers/d-icon";
import { i18n } from "discourse-i18n";
import {
  buildConceptForest,
  computeIcicleLayout,
  DEEP_THRESHOLD_DEPTH,
  getBranchBaseColor,
  getNodeColor,
} from "discourse/plugins/discourse-ai/discourse/lib/concept-hierarchy";

const eq = (a, b) => a === b;
const gt = (a, b) => a > b;
const add = (a, b) => a + b;
const safeStyle = (str) => trustHTML(str);

const INITIAL_TREE_ROW_LIMIT = 120;

function truncateLabel(text, maxPx, charWidth = 6.5) {
  const str = String(text || "");
  const maxChars = Math.max(3, Math.floor((maxPx - 10) / charWidth));
  if (str.length <= maxChars) {
    return str;
  }
  return `${str.slice(0, Math.max(2, maxChars - 1))}…`;
}

function quoteFilterTerm(value) {
  const trimmed = String(value || "").trim();
  if (!/[\s,+'"()]/.test(trimmed)) {
    return trimmed;
  }
  return trimmed.includes('"') ? `'${trimmed}'` : `"${trimmed}"`;
}

function depthBadgeTier(depth) {
  if (depth >= 6) {
    return "critical";
  }
  if (depth >= DEEP_THRESHOLD_DEPTH) {
    return "warn";
  }
  return "normal";
}

function levelRange(count) {
  return Array.from({ length: Math.max(0, count) }, (_, i) => i);
}

function formatPercentage(value) {
  return `${Math.round((Number(value) || 0) * 100)}%`;
}

export default class AiConceptsHierarchy extends Component {
  @service toasts;

  @tracked rawNodes = [];
  @tracked meta = {};
  @tracked isLoading = true;
  @tracked isMutating = false;

  // Shared exploration state
  @tracked searchQuery = "";
  @tracked selectedDepthFilter = null;
  @tracked selectedNodeId = null;
  @tracked hoveredNodeId = null;
  @tracked selectedDetails = null;

  // Tree view state
  @tracked treeFilterPreset = "all"; // all | deep | inversion | hollow | standalone | candidate
  @tracked treeFocusNodeId = null;
  @tracked expandedIds = new Set();
  @tracked treeRowLimit = INITIAL_TREE_ROW_LIMIT;

  // Depth Map (Icicle) state
  @tracked icicleFocusNodeId = null;
  @tracked icicleMetric = "concepts"; // concepts | topics
  @tracked icicleColorBy = "branch"; // branch | depth | inversion
  @tracked icicleScope = "auto"; // auto | deep | top12 | all
  @tracked icicleWideCols = false;

  #didInitExpanded = false;
  #detailCache = new Map();
  #detailRequestId = 0;

  constructor() {
    super(...arguments);
    this.#applyInitialArgs();
    this.loadTree();
  }

  get forest() {
    return buildConceptForest(this.rawNodes);
  }

  get stats() {
    return this.forest.stats;
  }

  get selectedNode() {
    if (!this.selectedNodeId) {
      return null;
    }
    return this.forest.byId.get(this.selectedNodeId) || null;
  }

  get activeInspectNode() {
    if (this.hoveredNodeId) {
      const hovered = this.forest.byId.get(this.hoveredNodeId);
      if (hovered) {
        return hovered;
      }
    }
    return this.selectedNode;
  }

  get activeInspectDetails() {
    const node = this.activeInspectNode;
    if (!node) {
      return null;
    }
    if (this.selectedDetails?.id === node.id) {
      return this.selectedDetails;
    }
    return this.#detailCache.get(node.id) || null;
  }

  get activeInspectDescription() {
    return (
      this.activeInspectDetails?.description ||
      this.activeInspectNode?.description ||
      ""
    );
  }

  get crossBranchNeighbors() {
    const node = this.activeInspectNode;
    const neighbors = this.activeInspectDetails?.neighbors || [];
    if (!node || neighbors.length === 0) {
      return [];
    }

    return neighbors
      .filter((neighbor) => {
        const target = this.forest.byId.get(neighbor.id);
        return target && target.rootId !== node.rootId;
      })
      .slice(0, 3)
      .map((neighbor) => {
        const target = this.forest.byId.get(neighbor.id);
        const root = this.forest.byId.get(target.rootId);
        return {
          ...neighbor,
          rootName: root && root.id !== target.id ? root.name : null,
          similarityText: formatPercentage(neighbor.similarity),
        };
      });
  }

  get hasDepthFilter() {
    return this.selectedDepthFilter !== null;
  }

  get normalizedQuery() {
    return this.searchQuery.trim().toLowerCase();
  }

  get matchingNodeIds() {
    const q = this.normalizedQuery;
    if (!q && this.selectedDepthFilter === null) {
      return null;
    }
    const matches = new Set();
    for (const n of this.forest.allNodes) {
      const textOk =
        !q ||
        n.name.toLowerCase().includes(q) ||
        n.aliases.some((a) => a.toLowerCase().includes(q));
      const depthOk =
        this.selectedDepthFilter === null ||
        n.depth === this.selectedDepthFilter;
      if (textOk && depthOk) {
        matches.add(n.id);
      }
    }
    return matches;
  }

  /* Tree table */
  get treeFocusNode() {
    return this.treeFocusNodeId
      ? this.forest.byId.get(this.treeFocusNodeId) || null
      : null;
  }

  get treeAllRows() {
    const forest = this.forest;
    const focus = this.treeFocusNode;
    const startRoots = focus ? [focus] : forest.roots;
    const baseDepth = focus ? focus.depth : 0;

    const q = this.normalizedQuery;
    const preset = this.treeFilterPreset;
    const depthFilter = this.selectedDepthFilter;
    const hasFilter = Boolean(q) || preset !== "all" || depthFilter !== null;

    const directMatchIds = new Set();
    const keepIds = new Set();

    if (hasFilter) {
      for (const n of forest.allNodes) {
        let ok = true;
        if (q) {
          ok =
            n.name.toLowerCase().includes(q) ||
            n.aliases.some((a) => a.toLowerCase().includes(q));
        }
        if (ok && depthFilter !== null) {
          ok = n.depth === depthFilter;
        }
        if (ok && preset === "deep") {
          ok = n.isDeep;
        } else if (ok && preset === "inversion") {
          ok = n.isTopicInversion;
        } else if (ok && preset === "hollow") {
          ok = n.isHollowWrapper;
        } else if (ok && preset === "standalone") {
          ok = n.isStandalone;
        } else if (ok && preset === "candidate") {
          ok = n.status === "candidate";
        }
        if (ok) {
          directMatchIds.add(n.id);
          keepIds.add(n.id);
          for (const anc of n.ancestors) {
            keepIds.add(anc.id);
          }
        }
      }
    }

    const rows = [];
    const walk = (node) => {
      if (hasFilter && !keepIds.has(node.id)) {
        return;
      }

      const relDepth = Math.max(0, node.depth - baseDepth);
      const visibleChildren = hasFilter
        ? node.children.filter((c) => keepIds.has(c.id))
        : node.children;
      const isExpanded =
        hasFilter ||
        this.expandedIds.has(node.id) ||
        visibleChildren.length === 0;

      rows.push({
        node,
        relDepth,
        guides: levelRange(Math.min(relDepth, 12)),
        hasChildren: node.children.length > 0,
        isExpanded: hasFilter ? true : this.expandedIds.has(node.id),
        isMatch: hasFilter ? directMatchIds.has(node.id) : false,
        isDimmed: hasFilter && !directMatchIds.has(node.id),
        tier: depthBadgeTier(node.depth),
        branchColor: getBranchBaseColor(node),
        canPromoteUp: node.depth >= 1,
        canDetachToRoot: node.depth >= 2,
        grandparentName:
          node.ancestors.length >= 2
            ? node.ancestors[node.ancestors.length - 2].name
            : i18n("discourse_ai.concepts.hierarchy.top_level_root"),
      });

      if (visibleChildren.length > 0 && isExpanded) {
        for (const child of visibleChildren) {
          walk(child);
        }
      }
    };

    for (const root of startRoots) {
      walk(root);
    }

    return rows;
  }

  get treeVisibleRows() {
    return this.treeAllRows.slice(0, this.treeRowLimit);
  }

  get hasMoreTreeRows() {
    return this.treeAllRows.length > this.treeRowLimit;
  }

  get hiddenTreeRowsCount() {
    return Math.max(0, this.treeAllRows.length - this.treeRowLimit);
  }

  /* Depth map (Icicle) */
  get icicleFocusNode() {
    return this.icicleFocusNodeId
      ? this.forest.byId.get(this.icicleFocusNodeId) || null
      : null;
  }

  get icicleLayout() {
    const height = this.icicleFocusNode ? 600 : 570;
    const layout = computeIcicleLayout(this.forest.roots, {
      containerWidth: 740,
      height,
      minColWidth: this.icicleWideCols ? 128 : 58,
      metric: this.icicleMetric,
      focusNode: this.icicleFocusNode,
      scope: this.icicleScope,
      minRenderHeight: this.icicleFocusNode ? 2.5 : 3.5,
    });

    const matches = this.matchingNodeIds;
    const matchAncestors = new Set();
    if (matches) {
      for (const id of matches) {
        const node = this.forest.byId.get(id);
        if (node) {
          node.ancestors.forEach((a) => matchAncestors.add(a.id));
        }
      }
    }

    const decoratedRects = layout.rects.map((r) => {
      const isSelected = r.node.id === this.selectedNodeId;
      const isMatch = matches ? matches.has(r.node.id) : false;
      const isOnMatchPath = matches
        ? isMatch || matchAncestors.has(r.node.id)
        : true;
      const fill = getNodeColor(r.node, this.icicleColorBy);
      const charW = r.isCompactLabel ? 6.1 : 6.7;
      const prefix = r.node.isTopicInversion ? "⚡ " : "";
      const label = truncateLabel(`${prefix}${r.node.name}`, r.w, charW);
      const metaText = r.node.isTopicInversion
        ? `${r.node.topics_count}t (${r.node.inversionRatio}×) · ${r.node.descendantCount} sub`
        : r.node.descendantCount > 0
          ? `${r.node.topics_count}d · ${r.node.totalTopics}t · ${r.node.descendantCount} sub`
          : i18n("discourse_ai.concepts.hierarchy.child_topics_count", {
              count: r.node.topics_count,
            });

      return {
        ...r,
        fill,
        isSelected,
        isMatch,
        isDimmed: Boolean(matches) && !isOnMatchPath,
        label,
        metaText: truncateLabel(metaText, r.w, 5.9),
        textX: r.x + 5,
        textY: r.showMeta
          ? r.y + 13.5
          : r.y + r.h / 2 + (r.isCompactLabel ? 3.2 : 3.8),
        metaY: r.y + 26,
      };
    });

    let footerSummary = null;
    if (layout.footerMeta) {
      const parts = [];
      if (layout.footerMeta.hiddenBranchCount > 0) {
        parts.push(
          i18n("discourse_ai.concepts.hierarchy.depth_map.footer_shallow", {
            branches: layout.footerMeta.hiddenBranchCount,
            concepts: layout.footerMeta.hiddenBranchNodes,
          })
        );
      }
      if (layout.footerMeta.standaloneCount > 0) {
        parts.push(
          i18n("discourse_ai.concepts.hierarchy.depth_map.footer_standalone", {
            count: layout.footerMeta.standaloneCount,
          })
        );
      }
      footerSummary = {
        ...layout.footerMeta,
        text: i18n("discourse_ai.concepts.hierarchy.depth_map.footer_action", {
          summary: parts.join(" · "),
        }),
      };
    }

    return {
      ...layout,
      rects: decoratedRects,
      footerSummary,
      deepZoneX: layout.thresholdX,
      deepZoneWidth:
        layout.thresholdX !== null ? layout.width - layout.thresholdX : 0,
    };
  }

  /* Inspector helpers */
  get inspectFilterQuery() {
    const node = this.activeInspectNode;
    if (!node || node.status === "retired" || node.topics_count <= 0) {
      return null;
    }
    const token = node.slug?.trim() || quoteFilterTerm(node.name);
    return `concept:${token}`;
  }

  get inspectGrandparent() {
    const node = this.activeInspectNode;
    if (!node || node.ancestors.length < 2) {
      return null;
    }
    return node.ancestors[node.ancestors.length - 2];
  }

  get inspectParent() {
    const node = this.activeInspectNode;
    if (!node || !node.parentNode) {
      return null;
    }
    return node.parentNode;
  }

  get inspectMoveUpLabel() {
    if (this.inspectGrandparent) {
      return i18n("discourse_ai.concepts.hierarchy.move_up_under", {
        parent: truncateLabel(this.inspectGrandparent.name, 160, 6.5),
      });
    }
    return i18n("discourse_ai.concepts.hierarchy.promote_to_top");
  }

  async loadTree() {
    this.isLoading = true;
    try {
      const response = await ajax(
        "/admin/plugins/discourse-ai/ai-concepts/tree.json"
      );
      if (this.isDestroying) {
        return;
      }
      this.rawNodes = response.nodes || [];
      this.meta = response.meta || {};
      this.#detailCache.clear();
      this.#initializeDefaultsAfterLoad();
      if (this.selectedNodeId) {
        this.#loadNodeDetails(this.selectedNodeId);
      }
    } catch (error) {
      if (!this.isDestroying) {
        popupAjaxError(error);
      }
    } finally {
      if (!this.isDestroying) {
        this.isLoading = false;
      }
    }
  }

  /* Actions */
  @action
  onSearchInput(event) {
    this.searchQuery = event.target?.value || "";
    this.treeRowLimit = INITIAL_TREE_ROW_LIMIT;
  }

  @action
  toggleDepthBar(depth) {
    this.selectedDepthFilter =
      this.selectedDepthFilter === depth ? null : depth;
    this.treeRowLimit = INITIAL_TREE_ROW_LIMIT;
  }

  @action
  toggleDeepQuickFilter() {
    if (this.args.mode === "tree") {
      this.treeFilterPreset = this.treeFilterPreset === "deep" ? "all" : "deep";
      this.treeRowLimit = INITIAL_TREE_ROW_LIMIT;
    } else {
      this.icicleColorBy = this.icicleColorBy === "depth" ? "branch" : "depth";
    }
  }

  @action
  setTreePreset(preset) {
    this.treeFilterPreset = preset;
    this.treeRowLimit = INITIAL_TREE_ROW_LIMIT;
  }

  @action
  showAllTreeRows() {
    this.treeRowLimit = this.treeAllRows.length;
  }

  @action
  toggleExpand(nodeId) {
    const next = new Set(this.expandedIds);
    if (next.has(nodeId)) {
      next.delete(nodeId);
    } else {
      next.add(nodeId);
    }
    this.expandedIds = next;
  }

  @action
  expandAllTree() {
    const next = new Set();
    for (const n of this.forest.allNodes) {
      if (n.children.length > 0) {
        next.add(n.id);
      }
    }
    this.expandedIds = next;
  }

  @action
  collapseAllTree() {
    this.expandedIds = new Set();
    this.treeRowLimit = INITIAL_TREE_ROW_LIMIT;
  }

  @action
  focusTreeSubtree(nodeId) {
    this.treeFocusNodeId = nodeId;
    this.treeRowLimit = INITIAL_TREE_ROW_LIMIT;
    if (nodeId) {
      const node = this.forest.byId.get(nodeId);
      if (node) {
        const exp = new Set(this.expandedIds);
        const walk = (n, d = 0) => {
          if (n.children.length > 0 && d < 6) {
            exp.add(n.id);
            n.children.forEach((c) => walk(c, d + 1));
          }
        };
        walk(node);
        this.expandedIds = exp;
      }
    }
  }

  @action
  selectNode(nodeId) {
    this.selectedNodeId = nodeId;
    this.#loadNodeDetails(nodeId);
  }

  @action
  onNodeKeyDown(nodeId, event) {
    if (event.key === "Enter" || event.key === " ") {
      event.preventDefault();
      this.selectNode(nodeId);
    }
  }

  @action
  onFooterKeyDown(event) {
    if (event.key === "Enter" || event.key === " ") {
      event.preventDefault();
      this.showAllInTree();
    }
  }

  @action
  hoverNode(nodeId) {
    this.hoveredNodeId = nodeId;
  }

  @action
  zoomIcicleTo(nodeId) {
    this.icicleFocusNodeId = nodeId;
    if (nodeId) {
      this.selectedNodeId = nodeId;
      this.#loadNodeDetails(nodeId);
    }
  }

  @action
  setIcicleScope(scope) {
    this.icicleScope = scope;
    this.icicleFocusNodeId = null;
  }

  @action
  setIcicleMetric(metric) {
    this.icicleMetric = metric;
  }

  @action
  setIcicleColorBy(mode) {
    this.icicleColorBy = mode;
  }

  @action
  toggleIcicleWideCols() {
    this.icicleWideCols = !this.icicleWideCols;
  }

  @action
  showAllInTree() {
    this.treeFilterPreset = "all";
    this.treeFocusNodeId = null;
    this.args.onSwitchMode?.("tree");
  }

  @action
  async promoteUpOneLevel(node) {
    if (!node || node.depth < 1 || this.isMutating) {
      return;
    }
    const grandparent =
      node.ancestors.length >= 2
        ? node.ancestors[node.ancestors.length - 2]
        : null;
    const nextParentId = grandparent ? grandparent.id : null;
    const message = grandparent
      ? i18n("discourse_ai.concepts.hierarchy.moved_up", {
          name: node.name,
          parent: grandparent.name,
        })
      : i18n("discourse_ai.concepts.hierarchy.promoted_to_root", {
          name: node.name,
        });
    await this.#reparentNode(node, nextParentId, message);
  }

  @action
  async promoteToRoot(node) {
    if (!node || !node.parent_id || this.isMutating) {
      return;
    }
    const message =
      node.descendantCount > 0
        ? i18n("discourse_ai.concepts.hierarchy.detached_to_root", {
            name: node.name,
            count: node.descendantCount,
          })
        : i18n("discourse_ai.concepts.hierarchy.promoted_to_root", {
            name: node.name,
          });
    await this.#reparentNode(node, null, message);
  }

  @action
  triggerMerge(node) {
    this.args.onOpenMergeModal?.(node, () => {
      this.loadTree();
    });
  }

  #applyInitialArgs() {
    const opts = this.args.initialState || {};
    if (opts.preset) {
      this.treeFilterPreset = opts.preset;
    }
    if (opts.colorBy) {
      this.icicleColorBy = opts.colorBy;
    }
    if (opts.metric) {
      this.icicleMetric = opts.metric;
    }
    if (opts.scope) {
      this.icicleScope = opts.scope;
    }
  }

  async #loadNodeDetails(nodeId) {
    if (!nodeId) {
      this.selectedDetails = null;
      return;
    }

    if (this.#detailCache.has(nodeId)) {
      this.selectedDetails = this.#detailCache.get(nodeId);
      return;
    }

    const requestId = ++this.#detailRequestId;
    this.selectedDetails = null;

    try {
      const detail = await ajax(
        `/admin/plugins/discourse-ai/ai-concepts/${nodeId}.json`
      );
      if (this.isDestroying || requestId !== this.#detailRequestId) {
        return;
      }
      const entry = {
        id: nodeId,
        description: detail.ai_concept?.description || "",
        neighbors: detail.neighbor_concepts || [],
      };
      this.#detailCache.set(nodeId, entry);
      this.selectedDetails = entry;
    } catch {
      // Detail panel degrades gracefully without optional description/neighbors
    }
  }

  #initializeDefaultsAfterLoad() {
    const forest = this.forest;
    const opts = this.args.initialState || {};

    if (!this.#didInitExpanded) {
      const initialExpanded = new Set();
      if (forest.roots.length <= 30) {
        for (const n of forest.allNodes) {
          if (n.depth <= 1 && n.children.length > 0) {
            initialExpanded.add(n.id);
          }
        }
      } else {
        const firstDeepRoot = forest.roots.find(
          (r) => r.maxSubtreeDepth >= DEEP_THRESHOLD_DEPTH
        );
        if (firstDeepRoot) {
          initialExpanded.add(firstDeepRoot.id);
        }
      }
      this.expandedIds = initialExpanded;
      this.#didInitExpanded = true;
    }

    if (opts.selectName && !this.selectedNodeId) {
      const found = forest.allNodes.find(
        (n) => n.name.toLowerCase() === opts.selectName.toLowerCase()
      );
      if (found) {
        this.selectedNodeId = found.id;
      }
    }

    if (opts.focusName) {
      const found = forest.allNodes.find(
        (n) => n.name.toLowerCase() === opts.focusName.toLowerCase()
      );
      if (found) {
        if (this.args.mode === "icicle") {
          this.icicleFocusNodeId = found.id;
        } else if (this.args.mode === "tree") {
          this.treeFocusNodeId = found.id;
          const exp = new Set(this.expandedIds);
          const walk = (node, depth = 0) => {
            if (node.children.length > 0 && depth < 5) {
              exp.add(node.id);
              node.children.forEach((c) => walk(c, depth + 1));
            }
          };
          walk(found);
          this.expandedIds = exp;
        }
      }
    }

    if (
      (!this.selectedNodeId || !forest.byId.has(this.selectedNodeId)) &&
      forest.allNodes.length > 0
    ) {
      const biggestInversion = forest.allNodes
        .filter((n) => n.isTopicInversion && n.descendantCount >= 10)
        .sort(
          (a, b) =>
            b.descendantCount - a.descendantCount ||
            b.topics_count - a.topics_count
        )[0];
      const deepWithChildren = forest.allNodes
        .filter((n) => n.depth >= 5 && n.children.length > 0)
        .sort((a, b) => b.depth - a.depth || b.totalTopics - a.totalTopics)[0];
      const deepest = forest.allNodes
        .slice()
        .sort((a, b) => b.depth - a.depth || b.totalTopics - a.totalTopics)[0];
      this.selectedNodeId = (
        biggestInversion ||
        deepWithChildren ||
        deepest
      ).id;
    }
  }

  async #reparentNode(node, newParentId, successMessage) {
    this.isMutating = true;
    try {
      await ajax(`/admin/plugins/discourse-ai/ai-concepts/${node.id}.json`, {
        type: "PUT",
        contentType: "application/json",
        data: JSON.stringify({ ai_concept: { parent_id: newParentId } }),
      });
      this.toasts.success({
        data: { message: successMessage },
        duration: "short",
      });
      await this.loadTree();
      this.args.onMutated?.();
    } catch (error) {
      popupAjaxError(error);
    } finally {
      this.isMutating = false;
    }
  }

  <template>
    <div class="ai-concepts-hierarchy" data-mode={{@mode}}>
      {{#if this.isLoading}}
        <div class="ai-concepts-hierarchy__loading">
          {{i18n "discourse_ai.concepts.hierarchy.loading"}}
        </div>
      {{else}}
        <div class="ai-concepts-health">
          <div class="ai-concepts-health__kpis">
            <div class="ai-concepts-health__kpi">
              <span class="ai-concepts-health__kpi-label">
                {{i18n
                  "discourse_ai.concepts.hierarchy.health.active_and_candidate"
                }}
              </span>
              <span class="ai-concepts-health__kpi-value">
                {{this.stats.totalNodes}}
              </span>
              <span class="ai-concepts-health__kpi-sub">
                {{i18n
                  "discourse_ai.concepts.hierarchy.health.active_and_candidate_sub"
                  active=this.stats.activeCount
                  candidate=this.stats.candidateCount
                }}
              </span>
            </div>

            <div class="ai-concepts-health__kpi">
              <span class="ai-concepts-health__kpi-label">
                {{i18n
                  "discourse_ai.concepts.hierarchy.health.top_level_shape"
                }}
              </span>
              <span class="ai-concepts-health__kpi-value">
                {{this.stats.branchRootsCount}}
                <span class="ai-concepts-health__kpi-unit">
                  {{i18n "discourse_ai.concepts.hierarchy.health.trees_unit"}}
                </span>
              </span>
              <span class="ai-concepts-health__kpi-sub">
                {{i18n
                  "discourse_ai.concepts.hierarchy.health.top_level_shape_sub"
                  deep=this.stats.deepBranchRootsCount
                  standalone=this.stats.standaloneCount
                }}
              </span>
            </div>

            <div
              class="ai-concepts-health__kpi
                {{if (gt this.stats.maxLevels 4) '--warn'}}"
            >
              <span class="ai-concepts-health__kpi-label">
                {{i18n "discourse_ai.concepts.hierarchy.health.max_depth"}}
              </span>
              <span class="ai-concepts-health__kpi-value">
                {{this.stats.maxLevels}}
                <span class="ai-concepts-health__kpi-unit">
                  {{i18n "discourse_ai.concepts.hierarchy.health.levels_unit"}}
                </span>
              </span>
              <span class="ai-concepts-health__kpi-sub">
                {{i18n
                  "discourse_ai.concepts.hierarchy.health.max_depth_sub"
                  avg=this.stats.avgLevels
                }}
              </span>
            </div>

            <button
              class="ai-concepts-health__kpi ai-concepts-health__kpi--interactive
                {{if (gt this.stats.deepCount 0) '--danger'}}"
              type="button"
              {{on "click" this.toggleDeepQuickFilter}}
            >
              <span class="ai-concepts-health__kpi-label">
                {{dIcon "triangle-exclamation"}}
                {{i18n "discourse_ai.concepts.hierarchy.health.deep_concepts"}}
              </span>
              <span class="ai-concepts-health__kpi-value">
                {{this.stats.deepCount}}
              </span>
              <span class="ai-concepts-health__kpi-sub">
                {{i18n
                  "discourse_ai.concepts.hierarchy.health.deep_concepts_sub"
                  inversions=this.stats.inversionCount
                  wrappers=this.stats.hollowWrapperCount
                }}
              </span>
            </button>
          </div>

          <div class="ai-concepts-health__histogram">
            <div class="ai-concepts-health__histogram-header">
              <span class="ai-concepts-health__histogram-title">
                {{i18n
                  "discourse_ai.concepts.hierarchy.health.depth_histogram_title"
                }}
              </span>
              {{#if this.hasDepthFilter}}
                <button
                  class="btn-flat ai-concepts-health__clear-depth"
                  type="button"
                  {{on
                    "click"
                    (fn this.toggleDepthBar this.selectedDepthFilter)
                  }}
                >
                  {{i18n
                    "discourse_ai.concepts.hierarchy.health.showing_level_clear"
                    level=(add this.selectedDepthFilter 1)
                  }}
                </button>
              {{/if}}
            </div>
            <div class="ai-concepts-health__bars">
              {{#each this.stats.depthHistogram as |bucket|}}
                <button
                  class="ai-concepts-health__bar-btn
                    {{if bucket.isDeep '--deep'}}
                    {{if
                      (eq this.selectedDepthFilter bucket.depth)
                      '--selected'
                    }}"
                  title={{i18n
                    "discourse_ai.concepts.hierarchy.health.level_bar_title"
                    level=bucket.level
                    count=bucket.count
                  }}
                  type="button"
                  {{on "click" (fn this.toggleDepthBar bucket.depth)}}
                >
                  <span class="ai-concepts-health__bar-count">
                    {{bucket.count}}
                  </span>
                  <span class="ai-concepts-health__bar-track">
                    <span
                      class="ai-concepts-health__bar-fill"
                      style={{safeStyle
                        (concat "height: " bucket.pctHeight "%")
                      }}
                    ></span>
                  </span>
                  <span class="ai-concepts-health__bar-level">
                    {{i18n
                      "discourse_ai.concepts.hierarchy.level_short"
                      level=bucket.level
                    }}
                  </span>
                </button>
              {{/each}}
            </div>
          </div>
        </div>

        {{#if (eq @mode "tree")}}
          <div class="ai-concepts-tree">
            <div class="ai-concepts-toolbar">
              <div class="ai-concepts-toolbar__search">
                {{dIcon "magnifying-glass"}}
                <input
                  class="ai-concepts-toolbar__input"
                  placeholder={{i18n
                    "discourse_ai.concepts.hierarchy.tree.search_placeholder"
                  }}
                  type="search"
                  value={{this.searchQuery}}
                  {{on "input" this.onSearchInput}}
                />
              </div>

              <div class="ai-concepts-toolbar__chips">
                <button
                  class="ai-concepts-chip
                    {{if (eq this.treeFilterPreset 'all') '--active'}}"
                  data-preset="all"
                  type="button"
                  {{on "click" (fn this.setTreePreset "all")}}
                >
                  {{i18n
                    "discourse_ai.concepts.hierarchy.tree.all_chip"
                    count=this.stats.totalNodes
                  }}
                </button>
                <button
                  class="ai-concepts-chip --warn
                    {{if (eq this.treeFilterPreset 'deep') '--active'}}"
                  data-preset="deep"
                  type="button"
                  {{on "click" (fn this.setTreePreset "deep")}}
                >
                  {{i18n
                    "discourse_ai.concepts.hierarchy.tree.deep_chip"
                    count=this.stats.deepCount
                  }}
                </button>
                <button
                  class="ai-concepts-chip --warn
                    {{if (eq this.treeFilterPreset 'inversion') '--active'}}"
                  data-preset="inversion"
                  type="button"
                  {{on "click" (fn this.setTreePreset "inversion")}}
                >
                  {{i18n
                    "discourse_ai.concepts.hierarchy.tree.inversions_chip"
                    count=this.stats.inversionCount
                  }}
                </button>
                <button
                  class="ai-concepts-chip
                    {{if (eq this.treeFilterPreset 'hollow') '--active'}}"
                  data-preset="hollow"
                  type="button"
                  {{on "click" (fn this.setTreePreset "hollow")}}
                >
                  {{i18n
                    "discourse_ai.concepts.hierarchy.tree.wrappers_chip"
                    count=this.stats.hollowWrapperCount
                  }}
                </button>
                <button
                  class="ai-concepts-chip
                    {{if (eq this.treeFilterPreset 'standalone') '--active'}}"
                  data-preset="standalone"
                  type="button"
                  {{on "click" (fn this.setTreePreset "standalone")}}
                >
                  {{i18n
                    "discourse_ai.concepts.hierarchy.tree.standalone_chip"
                    count=this.stats.standaloneCount
                  }}
                </button>
                <button
                  class="ai-concepts-chip
                    {{if (eq this.treeFilterPreset 'candidate') '--active'}}"
                  data-preset="candidate"
                  type="button"
                  {{on "click" (fn this.setTreePreset "candidate")}}
                >
                  {{i18n
                    "discourse_ai.concepts.hierarchy.tree.candidates_chip"
                    count=this.stats.candidateCount
                  }}
                </button>
              </div>

              <div class="ai-concepts-toolbar__right">
                <DButton
                  class="btn-default btn-small"
                  @action={{this.expandAllTree}}
                  @label="discourse_ai.concepts.hierarchy.tree.expand_all"
                />
                <DButton
                  class="btn-default btn-small"
                  @action={{this.collapseAllTree}}
                  @label="discourse_ai.concepts.hierarchy.tree.collapse_all"
                />
              </div>
            </div>

            {{#if this.treeFocusNode}}
              <div class="ai-concepts-breadcrumb-bar">
                <span class="ai-concepts-breadcrumb-bar__label">
                  {{dIcon "crosshairs"}}
                  {{i18n
                    "discourse_ai.concepts.hierarchy.tree.focused_subtree"
                  }}
                </span>
                <button
                  class="ai-concepts-breadcrumb-bar__crumb"
                  type="button"
                  {{on "click" (fn this.focusTreeSubtree null)}}
                >
                  {{i18n "discourse_ai.concepts.hierarchy.tree.all_concepts"}}
                </button>
                {{#each this.treeFocusNode.ancestors as |anc|}}
                  <span class="ai-concepts-breadcrumb-bar__sep">›</span>
                  <button
                    class="ai-concepts-breadcrumb-bar__crumb"
                    type="button"
                    {{on "click" (fn this.focusTreeSubtree anc.id)}}
                  >
                    {{anc.name}}
                  </button>
                {{/each}}
                <span class="ai-concepts-breadcrumb-bar__sep">›</span>
                <span class="ai-concepts-breadcrumb-bar__current">
                  {{this.treeFocusNode.name}}
                </span>
                <DButton
                  class="btn-default btn-small ai-concepts-breadcrumb-bar__exit"
                  @action={{fn this.focusTreeSubtree null}}
                  @label="discourse_ai.concepts.hierarchy.tree.exit_focus"
                />
              </div>
            {{/if}}

            <table class="d-table ai-concepts-tree__table">
              <thead class="d-table__header">
                <tr>
                  <th>
                    {{i18n
                      "discourse_ai.concepts.hierarchy.tree.columns.hierarchy"
                    }}
                  </th>
                  <th>
                    {{i18n
                      "discourse_ai.concepts.hierarchy.tree.columns.depth"
                    }}
                  </th>
                  <th>{{i18n "discourse_ai.concepts.columns.status"}}</th>
                  <th>
                    {{i18n
                      "discourse_ai.concepts.hierarchy.tree.columns.topics"
                    }}
                  </th>
                  <th>
                    {{i18n
                      "discourse_ai.concepts.hierarchy.tree.columns.sub_concepts"
                    }}
                  </th>
                  <th></th>
                </tr>
              </thead>
              <tbody class="d-table__body">
                {{#each this.treeVisibleRows as |row|}}
                  <tr
                    class="d-table__row ai-concepts-tree__row
                      {{if row.isDimmed '--dimmed'}}
                      {{if row.isMatch '--matched'}}
                      {{if row.node.isDeep '--deep-row'}}"
                    data-concept-id={{row.node.id}}
                  >
                    <td
                      class="d-table__cell --overview ai-concepts-tree__name-cell"
                    >
                      <div class="ai-concepts-tree__indent-wrap">
                        {{#each row.guides as |g|}}
                          <span
                            class="ai-concepts-tree__guide"
                            data-guide={{g}}
                          ></span>
                        {{/each}}

                        {{#if row.hasChildren}}
                          <button
                            aria-expanded={{row.isExpanded}}
                            aria-label={{i18n
                              "discourse_ai.concepts.hierarchy.tree.toggle_children"
                            }}
                            class="ai-concepts-tree__toggle"
                            type="button"
                            {{on "click" (fn this.toggleExpand row.node.id)}}
                          >
                            {{#if row.isExpanded}}
                              {{dIcon "chevron-down"}}
                            {{else}}
                              {{dIcon "chevron-right"}}
                            {{/if}}
                          </button>
                        {{else}}
                          <span class="ai-concepts-tree__leaf-spacer"></span>
                        {{/if}}

                        <span
                          class="ai-concepts-tree__branch-dot"
                          style={{safeStyle
                            (concat "background:" row.branchColor)
                          }}
                        ></span>

                        <div class="ai-concepts-tree__node-content">
                          <div class="ai-concepts-tree__title-line">
                            <LinkTo
                              class="d-table__overview-link ai-concepts-tree__name-link"
                              @model={{row.node.id}}
                              @route="adminPlugins.show.discourse-ai-concepts.edit"
                            >
                              {{row.node.name}}
                            </LinkTo>

                            {{#if row.node.isTopicInversion}}
                              <span
                                class="ai-concepts-flag --inversion"
                                title={{i18n
                                  "discourse_ai.concepts.hierarchy.tree.inversion_flag_title"
                                  ratio=row.node.inversionRatio
                                }}
                              >
                                {{i18n
                                  "discourse_ai.concepts.hierarchy.tree.inversion_flag"
                                  ratio=row.node.inversionRatio
                                }}
                              </span>
                            {{/if}}

                            {{#if row.node.isHollowWrapper}}
                              <span
                                class="ai-concepts-flag --wrapper"
                                title={{i18n
                                  "discourse_ai.concepts.hierarchy.tree.wrapper_flag_title"
                                }}
                              >
                                {{i18n
                                  "discourse_ai.concepts.hierarchy.tree.wrapper_flag"
                                }}
                              </span>
                            {{/if}}

                            {{#if row.node.aliases.length}}
                              <span class="ai-concepts-tree__aliases-inline">
                                {{#each row.node.aliases as |al|}}
                                  <span class="ai-concepts-list__alias">
                                    {{al}}
                                  </span>
                                {{/each}}
                              </span>
                            {{/if}}
                          </div>
                        </div>
                      </div>
                    </td>

                    <td class="d-table__cell --detail">
                      <span
                        class="ai-concepts-depth-pill"
                        data-tier={{row.tier}}
                      >
                        {{i18n
                          "discourse_ai.concepts.hierarchy.level_short"
                          level=row.node.level
                        }}
                      </span>
                    </td>

                    <td class="d-table__cell --detail">
                      <span
                        class="ai-concept-status"
                        data-status={{row.node.status}}
                      >
                        {{i18n
                          (concat
                            "discourse_ai.concepts.statuses." row.node.status
                          )
                        }}
                      </span>
                    </td>

                    <td
                      class="d-table__cell --detail ai-concepts-tree__topics-cell"
                    >
                      <span class="ai-concepts-tree__direct-count">
                        {{row.node.topics_count}}
                      </span>
                      {{#if (gt row.node.descendantCount 0)}}
                        <span class="ai-concepts-tree__subtree-count">
                          /
                          {{row.node.totalTopics}}
                        </span>
                      {{/if}}
                    </td>

                    <td class="d-table__cell --detail">
                      {{#if (gt row.node.descendantCount 0)}}
                        <span class="ai-concepts-tree__children-summary">
                          {{i18n
                            "discourse_ai.concepts.hierarchy.tree.children_summary"
                            direct=row.node.children.length
                            total=row.node.descendantCount
                          }}
                        </span>
                      {{else}}
                        <span class="ai-concepts-tree__muted">—</span>
                      {{/if}}
                    </td>

                    <td class="d-table__cell --controls">
                      <div class="d-table__cell-actions">
                        {{#if row.hasChildren}}
                          <DButton
                            class="btn-default btn-small ai-concepts-tree__focus-btn"
                            @action={{fn this.focusTreeSubtree row.node.id}}
                            @icon="crosshairs"
                            @title="discourse_ai.concepts.hierarchy.tree.focus_subtree_title"
                          />
                        {{/if}}
                        {{#if row.canDetachToRoot}}
                          <DButton
                            class="btn-default btn-small ai-concepts-tree__detach-btn"
                            @action={{fn this.promoteToRoot row.node}}
                            @disabled={{this.isMutating}}
                            @icon="arrow-up-from-bracket"
                            @title="discourse_ai.concepts.hierarchy.detach_to_top"
                          />
                        {{/if}}
                        {{#if row.canPromoteUp}}
                          <DButton
                            class="btn-default btn-small ai-concepts-tree__move-up-btn"
                            @action={{fn this.promoteUpOneLevel row.node}}
                            @disabled={{this.isMutating}}
                            @icon="arrow-up"
                            @translatedTitle={{i18n
                              "discourse_ai.concepts.hierarchy.tree.move_up_title"
                              parent=row.grandparentName
                            }}
                          />
                        {{/if}}
                        <DButton
                          class="btn-default btn-small ai-concepts-tree__merge-btn"
                          @action={{fn this.triggerMerge row.node}}
                          @icon="code-merge"
                          @title="discourse_ai.concepts.hierarchy.tree.merge_title"
                        />
                        <DButton
                          class="btn-default btn-small"
                          @label="discourse_ai.concepts.edit"
                          @route="adminPlugins.show.discourse-ai-concepts.edit"
                          @routeModels={{row.node.id}}
                        />
                      </div>
                    </td>
                  </tr>
                {{/each}}
              </tbody>
            </table>

            {{#if this.hasMoreTreeRows}}
              <div class="ai-concepts-list__pagination">
                <DButton
                  class="btn-default ai-concepts-tree__show-more"
                  @action={{this.showAllTreeRows}}
                  @translatedLabel={{i18n
                    "discourse_ai.concepts.hierarchy.tree.show_remaining"
                    count=this.hiddenTreeRowsCount
                  }}
                />
              </div>
            {{/if}}
          </div>
        {{/if}}

        {{#if (eq @mode "icicle")}}
          <div class="ai-concepts-icicle">
            <div class="ai-concepts-toolbar">
              <div class="ai-concepts-toolbar__search">
                {{dIcon "magnifying-glass"}}
                <input
                  class="ai-concepts-toolbar__input"
                  placeholder={{i18n
                    "discourse_ai.concepts.hierarchy.depth_map.search_placeholder"
                  }}
                  type="search"
                  value={{this.searchQuery}}
                  {{on "input" this.onSearchInput}}
                />
              </div>

              {{#unless this.icicleFocusNode}}
                {{#if (gt this.stats.branchRootsCount 0)}}
                  <div class="ai-concepts-segmented">
                    {{#if (gt this.stats.deepBranchRootsCount 0)}}
                      <button
                        class="ai-concepts-segmented__btn
                          {{if
                            (eq this.icicleLayout.effectiveScope 'deep')
                            '--active'
                          }}"
                        type="button"
                        {{on "click" (fn this.setIcicleScope "deep")}}
                      >
                        {{i18n
                          "discourse_ai.concepts.hierarchy.depth_map.scope_deep"
                          count=this.stats.deepBranchRootsCount
                        }}
                      </button>
                    {{/if}}
                    {{#if (gt this.stats.branchRootsCount 12)}}
                      <button
                        class="ai-concepts-segmented__btn
                          {{if
                            (eq this.icicleLayout.effectiveScope 'top12')
                            '--active'
                          }}"
                        type="button"
                        {{on "click" (fn this.setIcicleScope "top12")}}
                      >
                        {{i18n
                          "discourse_ai.concepts.hierarchy.depth_map.scope_top"
                        }}
                      </button>
                    {{/if}}
                    <button
                      class="ai-concepts-segmented__btn
                        {{if
                          (eq this.icicleLayout.effectiveScope 'all')
                          '--active'
                        }}"
                      type="button"
                      {{on "click" (fn this.setIcicleScope "all")}}
                    >
                      {{i18n
                        "discourse_ai.concepts.hierarchy.depth_map.scope_all"
                        count=this.stats.branchRootsCount
                      }}
                    </button>
                  </div>
                {{/if}}
              {{/unless}}

              <div class="ai-concepts-segmented">
                <button
                  class="ai-concepts-segmented__btn
                    {{if (eq this.icicleMetric 'concepts') '--active'}}"
                  type="button"
                  {{on "click" (fn this.setIcicleMetric "concepts")}}
                >
                  {{i18n
                    "discourse_ai.concepts.hierarchy.depth_map.metric_concepts"
                  }}
                </button>
                <button
                  class="ai-concepts-segmented__btn
                    {{if (eq this.icicleMetric 'topics') '--active'}}"
                  type="button"
                  {{on "click" (fn this.setIcicleMetric "topics")}}
                >
                  {{i18n
                    "discourse_ai.concepts.hierarchy.depth_map.metric_topics"
                  }}
                </button>
              </div>

              <div class="ai-concepts-segmented">
                <button
                  class="ai-concepts-segmented__btn
                    {{if (eq this.icicleColorBy 'branch') '--active'}}"
                  type="button"
                  {{on "click" (fn this.setIcicleColorBy "branch")}}
                >
                  {{i18n
                    "discourse_ai.concepts.hierarchy.depth_map.color_branch"
                  }}
                </button>
                <button
                  class="ai-concepts-segmented__btn
                    {{if (eq this.icicleColorBy 'depth') '--active'}}"
                  type="button"
                  {{on "click" (fn this.setIcicleColorBy "depth")}}
                >
                  {{i18n
                    "discourse_ai.concepts.hierarchy.depth_map.color_depth"
                  }}
                </button>
                <button
                  class="ai-concepts-segmented__btn
                    {{if (eq this.icicleColorBy 'inversion') '--active'}}"
                  type="button"
                  {{on "click" (fn this.setIcicleColorBy "inversion")}}
                >
                  {{i18n
                    "discourse_ai.concepts.hierarchy.depth_map.color_inversion"
                  }}
                </button>
              </div>

              {{#if (gt this.icicleLayout.columns.length 6)}}
                <button
                  class="ai-concepts-chip {{if this.icicleWideCols '--active'}}"
                  title={{i18n
                    "discourse_ai.concepts.hierarchy.depth_map.wide_cols_title"
                  }}
                  type="button"
                  {{on "click" this.toggleIcicleWideCols}}
                >
                  {{i18n "discourse_ai.concepts.hierarchy.depth_map.wide_cols"}}
                </button>
              {{/if}}
            </div>

            {{#if this.icicleFocusNode}}
              <div class="ai-concepts-breadcrumb-bar">
                <span class="ai-concepts-breadcrumb-bar__label">
                  {{dIcon "magnifying-glass-plus"}}
                  {{i18n "discourse_ai.concepts.hierarchy.depth_map.zoomed_to"}}
                </span>
                <button
                  class="ai-concepts-breadcrumb-bar__crumb"
                  type="button"
                  {{on "click" (fn this.zoomIcicleTo null)}}
                >
                  {{i18n "discourse_ai.concepts.hierarchy.tree.all_concepts"}}
                </button>
                {{#each this.icicleFocusNode.ancestors as |anc|}}
                  <span class="ai-concepts-breadcrumb-bar__sep">›</span>
                  <button
                    class="ai-concepts-breadcrumb-bar__crumb"
                    type="button"
                    {{on "click" (fn this.zoomIcicleTo anc.id)}}
                  >
                    {{anc.name}}
                  </button>
                {{/each}}
                <span class="ai-concepts-breadcrumb-bar__sep">›</span>
                <span class="ai-concepts-breadcrumb-bar__current">
                  {{this.icicleFocusNode.name}}
                </span>
                <DButton
                  class="btn-default btn-small ai-concepts-breadcrumb-bar__exit"
                  @action={{fn this.zoomIcicleTo null}}
                  @label="discourse_ai.concepts.hierarchy.depth_map.reset_zoom"
                />
              </div>
            {{/if}}

            <div class="ai-concepts-split">
              <div class="ai-concepts-split__canvas">
                <div class="ai-concepts-icicle__scroll">
                  <svg
                    aria-label={{i18n
                      "discourse_ai.concepts.hierarchy.depth_map.aria_label"
                    }}
                    class="ai-concepts-icicle__svg"
                    height={{this.icicleLayout.height}}
                    role="img"
                    viewBox="0 0 {{this.icicleLayout.width}} {{this.icicleLayout.height}}"
                    width={{this.icicleLayout.width}}
                  >
                    {{#if (gt this.icicleLayout.deepZoneWidth 0)}}
                      <rect
                        class="ai-concepts-icicle__deep-zone"
                        height={{this.icicleLayout.height}}
                        width={{this.icicleLayout.deepZoneWidth}}
                        x={{this.icicleLayout.deepZoneX}}
                        y="0"
                      />
                      <line
                        class="ai-concepts-icicle__threshold"
                        x1={{this.icicleLayout.deepZoneX}}
                        x2={{this.icicleLayout.deepZoneX}}
                        y1="0"
                        y2={{this.icicleLayout.height}}
                      />
                    {{/if}}

                    {{#each this.icicleLayout.columns as |col|}}
                      <g
                        class="ai-concepts-icicle__col-header
                          {{if col.isDeep '--deep'}}"
                      >
                        <text
                          class="ai-concepts-icicle__col-label"
                          x={{add col.x 6}}
                          y="19"
                        >
                          L{{col.level}}{{if col.isDeep " ⚠" ""}}
                        </text>
                      </g>
                    {{/each}}

                    {{#each this.icicleLayout.rects as |r|}}
                      <g
                        class="ai-concepts-icicle__node
                          {{if r.isSelected '--selected'}}
                          {{if r.isDimmed '--dimmed'}}
                          {{if r.isMatch '--matched'}}"
                        data-concept-id={{r.node.id}}
                        role="button"
                        tabindex="0"
                        {{on "click" (fn this.selectNode r.node.id)}}
                        {{on "dblclick" (fn this.zoomIcicleTo r.node.id)}}
                        {{on "keydown" (fn this.onNodeKeyDown r.node.id)}}
                        {{on "mouseenter" (fn this.hoverNode r.node.id)}}
                        {{on "mouseleave" (fn this.hoverNode null)}}
                      >
                        <title>{{r.node.name}}
                          (L{{r.node.level}}
                          ·
                          {{r.node.status}}
                          ·
                          {{r.node.topics_count}}
                          /
                          {{r.node.totalTopics}})</title>
                        <rect
                          class="ai-concepts-icicle__rect"
                          fill={{r.fill}}
                          height={{r.h}}
                          rx="3"
                          width={{r.w}}
                          x={{r.x}}
                          y={{r.y}}
                        />
                        {{#if r.showLabel}}
                          <text
                            class="ai-concepts-icicle__label
                              {{if r.isCompactLabel '--compact'}}"
                            x={{r.textX}}
                            y={{r.textY}}
                          >
                            {{r.label}}
                          </text>
                        {{/if}}
                        {{#if r.showMeta}}
                          <text
                            class="ai-concepts-icicle__meta"
                            x={{r.textX}}
                            y={{r.metaY}}
                          >
                            {{r.metaText}}
                          </text>
                        {{/if}}
                      </g>
                    {{/each}}

                    {{#if this.icicleLayout.footerSummary}}
                      <g
                        class="ai-concepts-icicle__standalone"
                        role="button"
                        tabindex="0"
                        {{on "click" this.showAllInTree}}
                        {{on "keydown" this.onFooterKeyDown}}
                      >
                        <rect
                          class="ai-concepts-icicle__standalone-rect"
                          height={{this.icicleLayout.footerSummary.h}}
                          rx="4"
                          width={{this.icicleLayout.footerSummary.w}}
                          x={{this.icicleLayout.footerSummary.x}}
                          y={{this.icicleLayout.footerSummary.y}}
                        />
                        <text
                          class="ai-concepts-icicle__standalone-text"
                          x={{add this.icicleLayout.footerSummary.x 10}}
                          y={{add this.icicleLayout.footerSummary.y 20}}
                        >
                          {{this.icicleLayout.footerSummary.text}}
                        </text>
                      </g>
                    {{/if}}
                  </svg>
                </div>

                <div class="ai-concepts-canvas-hint">
                  {{i18n "discourse_ai.concepts.hierarchy.depth_map.hint"}}
                  {{#if this.icicleLayout.isHorizontallyScrollable}}
                    {{i18n
                      "discourse_ai.concepts.hierarchy.depth_map.hint_scroll"
                    }}
                  {{/if}}
                </div>
              </div>

              <aside class="ai-concepts-inspector">
                {{#if this.activeInspectNode}}
                  <div class="ai-concepts-inspector__header">
                    <div class="ai-concepts-inspector__badges">
                      <span
                        class="ai-concepts-depth-pill"
                        data-tier={{depthBadgeTier
                          this.activeInspectNode.depth
                        }}
                      >
                        {{i18n
                          "discourse_ai.concepts.hierarchy.level"
                          level=this.activeInspectNode.level
                        }}
                      </span>
                      <span
                        class="ai-concept-status"
                        data-status={{this.activeInspectNode.status}}
                      >
                        {{i18n
                          (concat
                            "discourse_ai.concepts.statuses."
                            this.activeInspectNode.status
                          )
                        }}
                      </span>
                    </div>
                    <h3 class="ai-concepts-inspector__title">
                      {{this.activeInspectNode.name}}
                    </h3>
                  </div>

                  <div class="ai-concepts-inspector__section">
                    <div class="ai-concepts-inspector__section-label">
                      {{i18n "discourse_ai.concepts.hierarchy.path_label"}}
                    </div>
                    <div class="ai-concepts-lineage">
                      {{#if this.activeInspectNode.ancestors.length}}
                        {{#each this.activeInspectNode.ancestors as |anc|}}
                          <button
                            class="ai-concepts-lineage__crumb"
                            type="button"
                            {{on "click" (fn this.selectNode anc.id)}}
                          >
                            {{anc.name}}
                          </button>
                          <span class="ai-concepts-lineage__sep">›</span>
                        {{/each}}
                      {{else}}
                        <span class="ai-concepts-lineage__root-tag">
                          {{i18n
                            "discourse_ai.concepts.hierarchy.top_level_root"
                          }}
                        </span>
                        <span class="ai-concepts-lineage__sep">·</span>
                      {{/if}}
                      <span class="ai-concepts-lineage__current">
                        {{this.activeInspectNode.name}}
                      </span>
                    </div>
                  </div>

                  {{#if this.activeInspectNode.isTopicInversion}}
                    <div class="ai-concepts-inspector__callout --danger">
                      {{dIcon "triangle-exclamation"}}
                      <span>
                        {{i18n
                          "discourse_ai.concepts.hierarchy.depth_map.inspector.inversion_callout"
                          ratio=this.activeInspectNode.inversionRatio
                          count=this.activeInspectNode.topics_count
                          parent=this.inspectParent.name
                          parent_count=this.inspectParent.topics_count
                          descendants=this.activeInspectNode.descendantCount
                        }}
                      </span>
                    </div>
                  {{else if this.activeInspectNode.isDeep}}
                    <div class="ai-concepts-inspector__callout --warn">
                      {{dIcon "triangle-exclamation"}}
                      <span>
                        {{i18n
                          "discourse_ai.concepts.hierarchy.depth_map.inspector.deep_callout"
                          level=this.activeInspectNode.level
                        }}
                      </span>
                    </div>
                  {{/if}}

                  <div class="ai-concepts-inspector__metrics">
                    <div class="ai-concepts-inspector__metric">
                      <span class="ai-concepts-inspector__metric-val">
                        {{this.activeInspectNode.topics_count}}
                      </span>
                      <span class="ai-concepts-inspector__metric-lbl">
                        {{i18n
                          "discourse_ai.concepts.hierarchy.depth_map.inspector.metric_direct"
                        }}
                      </span>
                    </div>
                    <div class="ai-concepts-inspector__metric">
                      <span class="ai-concepts-inspector__metric-val">
                        {{this.activeInspectNode.totalTopics}}
                      </span>
                      <span class="ai-concepts-inspector__metric-lbl">
                        {{i18n
                          "discourse_ai.concepts.hierarchy.depth_map.inspector.metric_subtree"
                        }}
                      </span>
                    </div>
                    <div class="ai-concepts-inspector__metric">
                      <span class="ai-concepts-inspector__metric-val">
                        {{this.activeInspectNode.children.length}}
                      </span>
                      <span class="ai-concepts-inspector__metric-lbl">
                        {{i18n
                          "discourse_ai.concepts.hierarchy.depth_map.inspector.metric_children"
                        }}
                      </span>
                    </div>
                    <div class="ai-concepts-inspector__metric">
                      <span class="ai-concepts-inspector__metric-val">
                        {{this.activeInspectNode.descendantCount}}
                      </span>
                      <span class="ai-concepts-inspector__metric-lbl">
                        {{i18n
                          "discourse_ai.concepts.hierarchy.depth_map.inspector.metric_descendants"
                        }}
                      </span>
                    </div>
                  </div>

                  {{#if this.activeInspectDescription}}
                    <p class="ai-concepts-inspector__desc">
                      {{this.activeInspectDescription}}
                    </p>
                  {{/if}}

                  {{#if this.activeInspectNode.children.length}}
                    <div class="ai-concepts-inspector__section">
                      <div class="ai-concepts-inspector__section-label">
                        {{i18n
                          "discourse_ai.concepts.hierarchy.depth_map.inspector.direct_sub_concepts"
                          count=this.activeInspectNode.children.length
                        }}
                      </div>
                      <ul class="ai-concepts-inspector__children">
                        {{#each this.activeInspectNode.children as |child|}}
                          <li>
                            <button
                              class="ai-concepts-inspector__child-btn"
                              type="button"
                              {{on "click" (fn this.selectNode child.id)}}
                            >
                              <span>{{child.name}}</span>
                              <span class="ai-concepts-inspector__child-meta">
                                {{child.topics_count}}
                              </span>
                            </button>
                          </li>
                        {{/each}}
                      </ul>
                    </div>
                  {{/if}}

                  {{#if this.crossBranchNeighbors.length}}
                    <div class="ai-concepts-inspector__section">
                      <div class="ai-concepts-inspector__section-label">
                        {{i18n
                          "discourse_ai.concepts.hierarchy.depth_map.inspector.cross_branch_neighbors"
                        }}
                      </div>
                      <ul class="ai-concepts-inspector__children">
                        {{#each this.crossBranchNeighbors as |neighbor|}}
                          <li>
                            <button
                              class="ai-concepts-inspector__child-btn"
                              type="button"
                              {{on "click" (fn this.selectNode neighbor.id)}}
                            >
                              <span>{{neighbor.name}}</span>
                              <span class="ai-concepts-inspector__child-meta">
                                {{neighbor.similarityText}}
                              </span>
                            </button>
                          </li>
                        {{/each}}
                      </ul>
                    </div>
                  {{/if}}

                  <div class="ai-concepts-inspector__actions">
                    {{#if this.activeInspectNode.children.length}}
                      <DButton
                        class="btn-primary btn-small ai-concepts-inspector__zoom-btn"
                        @action={{fn
                          this.zoomIcicleTo
                          this.activeInspectNode.id
                        }}
                        @icon="magnifying-glass-plus"
                        @label="discourse_ai.concepts.hierarchy.zoom_into_branch"
                      />
                    {{/if}}

                    {{#if (gt this.activeInspectNode.depth 1)}}
                      <DButton
                        class="btn-default btn-small ai-concepts-inspector__detach-btn"
                        @action={{fn this.promoteToRoot this.activeInspectNode}}
                        @disabled={{this.isMutating}}
                        @icon="arrow-up-from-bracket"
                        @label="discourse_ai.concepts.hierarchy.detach_to_top"
                      />
                    {{/if}}

                    {{#if (gt this.activeInspectNode.depth 0)}}
                      <DButton
                        class="btn-default btn-small ai-concepts-inspector__move-up-btn"
                        @action={{fn
                          this.promoteUpOneLevel
                          this.activeInspectNode
                        }}
                        @disabled={{this.isMutating}}
                        @icon="arrow-up"
                        @translatedLabel={{this.inspectMoveUpLabel}}
                      />
                    {{/if}}

                    <div class="ai-concepts-inspector__action-row">
                      <DButton
                        class="btn-default btn-small"
                        @icon="pencil"
                        @label="discourse_ai.concepts.edit"
                        @route="adminPlugins.show.discourse-ai-concepts.edit"
                        @routeModels={{this.activeInspectNode.id}}
                      />
                      <DButton
                        class="btn-default btn-small"
                        @action={{fn this.triggerMerge this.activeInspectNode}}
                        @icon="code-merge"
                        @label="discourse_ai.concepts.hierarchy.depth_map.inspector.merge_short"
                      />
                      {{#if this.inspectFilterQuery}}
                        <LinkTo
                          class="btn btn-default btn-small"
                          @query={{hash q=this.inspectFilterQuery}}
                          @route="discovery.filter"
                        >
                          {{dIcon "filter"}}
                          <span>
                            {{i18n
                              "discourse_ai.concepts.hierarchy.depth_map.inspector.topics_short"
                            }}
                          </span>
                        </LinkTo>
                      {{/if}}
                    </div>
                  </div>
                {{/if}}
              </aside>
            </div>
          </div>
        {{/if}}
      {{/if}}
    </div>
  </template>
}
