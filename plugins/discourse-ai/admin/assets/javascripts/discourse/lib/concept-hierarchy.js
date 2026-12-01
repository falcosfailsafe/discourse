export const DEEP_THRESHOLD_DEPTH = 4; // 0-indexed => Level 5+
export const INVERSION_MIN_TOPICS = 25;
export const INVERSION_MIN_RATIO = 2.0;

export const BRANCH_PALETTE = [
  { id: "indigo", fill: "#3b6fd8" },
  { id: "teal", fill: "#0f8a7e" },
  { id: "violet", fill: "#7c52c9" },
  { id: "amber", fill: "#c97b18" },
  { id: "emerald", fill: "#2a8f58" },
  { id: "rose", fill: "#c84b6b" },
  { id: "cyan", fill: "#1f7ea6" },
  { id: "plum", fill: "#9b4e8d" },
  { id: "olive", fill: "#5d7b46" },
];

export const STANDALONE_COLOR = "#64748b";

export const DEPTH_RISK_COLORS = [
  "#3b6fd8", // L1
  "#4c7ee0", // L2
  "#1e8a8a", // L3
  "#2f9c7f", // L4
  "#d97706", // L5 (warning)
  "#e0681e", // L6 (deep)
  "#d44522", // L7 (very deep)
  "#c92a2a", // L8 (severe)
  "#a61e22", // L9
  "#861924", // L10
  "#681220", // L11+
];

export function buildConceptForest(rawNodes = []) {
  const byId = new Map();

  for (const raw of rawNodes) {
    byId.set(raw.id, {
      ...raw,
      aliases: Array.isArray(raw.aliases) ? raw.aliases : [],
      topics_count: Number(raw.topics_count) || 0,
      posts_count: Number(raw.posts_count) || 0,
      children: [],
      depth: 0,
      level: 1,
      ancestors: [],
      parentNode: null,
      rootId: raw.id,
      branchIndex: -1,
      descendantCount: 0,
      maxSubtreeDepth: 0,
      deepDescendantCount: 0,
      totalTopics: Number(raw.topics_count) || 0,
      totalPosts: Number(raw.posts_count) || 0,
      isDeep: false,
      isHollowWrapper: false,
      isStandalone: false,
      isTopicInversion: false,
      inversionRatio: 0,
    });
  }

  const roots = [];

  for (const node of byId.values()) {
    const parent =
      node.parent_id && node.parent_id !== node.id
        ? byId.get(node.parent_id)
        : null;

    if (parent && !wouldCreateCycle(node.id, parent, byId)) {
      node.parentNode = parent;
      parent.children.push(node);
    } else {
      roots.push(node);
    }
  }

  function annotate(node, depth, ancestors, rootId) {
    node.depth = depth;
    node.level = depth + 1;
    node.ancestors = ancestors;
    node.rootId = rootId;
    node.isDeep = depth >= DEEP_THRESHOLD_DEPTH;

    if (node.parentNode) {
      const parentTopics = Math.max(1, node.parentNode.topics_count);
      const ratio = node.topics_count / parentTopics;
      if (
        node.topics_count >= INVERSION_MIN_TOPICS &&
        ratio >= INVERSION_MIN_RATIO
      ) {
        node.isTopicInversion = true;
        node.inversionRatio = Number(ratio.toFixed(1));
      }
    }

    let descendantCount = 0;
    let deepDescendantCount = 0;
    let totalTopics = node.topics_count;
    let totalPosts = node.posts_count;
    let maxSubtreeDepth = depth;

    const nextAncestors = [...ancestors, node];
    for (const child of node.children) {
      annotate(child, depth + 1, nextAncestors, rootId);
      descendantCount += 1 + child.descendantCount;
      deepDescendantCount += (child.isDeep ? 1 : 0) + child.deepDescendantCount;
      totalTopics += child.totalTopics;
      totalPosts += child.totalPosts;
      if (child.maxSubtreeDepth > maxSubtreeDepth) {
        maxSubtreeDepth = child.maxSubtreeDepth;
      }
    }

    node.descendantCount = descendantCount;
    node.deepDescendantCount = deepDescendantCount;
    node.totalTopics = totalTopics;
    node.totalPosts = totalPosts;
    node.maxSubtreeDepth = maxSubtreeDepth;
    node.isStandalone = depth === 0 && node.children.length === 0;
    node.isHollowWrapper =
      node.children.length === 1 && node.descendantCount >= 2;

    node.children.sort(sortNodes);
  }

  for (const root of roots) {
    annotate(root, 0, [], root.id);
  }

  roots.sort(sortNodes);

  let paletteCursor = 0;
  for (const root of roots) {
    const idx = root.isStandalone ? -1 : paletteCursor++;
    assignBranchIndex(root, idx);
  }

  const allNodes = Array.from(byId.values());
  const stats = computeHealthStats(allNodes, roots);

  return { roots, byId, allNodes, stats };
}

function wouldCreateCycle(nodeId, candidateParent, byId) {
  const seen = new Set([nodeId]);
  let cur = candidateParent;
  while (cur) {
    if (seen.has(cur.id)) {
      return true;
    }
    seen.add(cur.id);
    cur = cur.parent_id ? byId.get(cur.parent_id) : null;
  }
  return false;
}

function sortNodes(a, b) {
  if (b.descendantCount !== a.descendantCount) {
    return b.descendantCount - a.descendantCount;
  }
  if (b.totalTopics !== a.totalTopics) {
    return b.totalTopics - a.totalTopics;
  }
  return a.name.localeCompare(b.name);
}

function assignBranchIndex(node, idx) {
  node.branchIndex = idx;
  for (const child of node.children) {
    assignBranchIndex(child, idx);
  }
}

export function getNodeColor(node, colorBy = "branch") {
  if (colorBy === "depth") {
    const idx = Math.min(node.depth, DEPTH_RISK_COLORS.length - 1);
    return DEPTH_RISK_COLORS[idx];
  }

  if (colorBy === "inversion") {
    if (node.isTopicInversion) {
      return "#c92a2a";
    }
    if (node.isDeep) {
      return "#d97706";
    }
    return "#5476a8";
  }

  if (node.isStandalone || node.branchIndex < 0) {
    return STANDALONE_COLOR;
  }

  const base = BRANCH_PALETTE[node.branchIndex % BRANCH_PALETTE.length].fill;
  return shadeHexForDepth(base, node.depth);
}

export function getBranchBaseColor(node) {
  if (node.isStandalone || node.branchIndex < 0) {
    return STANDALONE_COLOR;
  }
  return BRANCH_PALETTE[node.branchIndex % BRANCH_PALETTE.length].fill;
}

function shadeHexForDepth(hex, depth) {
  const r = parseInt(hex.slice(1, 3), 16);
  const g = parseInt(hex.slice(3, 5), 16);
  const b = parseInt(hex.slice(5, 7), 16);
  const factor = Math.min(depth * 0.035, 0.24);
  const nr = Math.round(r + (245 - r) * factor);
  const ng = Math.round(g + (245 - g) * factor);
  const nb = Math.round(b + (245 - b) * factor);
  return `#${nr.toString(16).padStart(2, "0")}${ng
    .toString(16)
    .padStart(2, "0")}${nb.toString(16).padStart(2, "0")}`;
}

export function computeHealthStats(allNodes, roots) {
  const maxDepth = allNodes.reduce((m, n) => Math.max(m, n.depth), 0);
  const totalDepth = allNodes.reduce((sum, n) => sum + n.depth, 0);
  const avgDepth = allNodes.length ? totalDepth / allNodes.length : 0;

  const histogramMap = new Map();
  for (let d = 0; d <= maxDepth; d++) {
    histogramMap.set(d, 0);
  }
  for (const n of allNodes) {
    histogramMap.set(n.depth, (histogramMap.get(n.depth) || 0) + 1);
  }

  const maxBucket = Math.max(1, ...histogramMap.values());
  const depthHistogram = Array.from(histogramMap.entries()).map(
    ([depth, count]) => ({
      depth,
      level: depth + 1,
      count,
      isDeep: depth >= DEEP_THRESHOLD_DEPTH,
      pctHeight: Math.max(8, Math.round((count / maxBucket) * 100)),
    })
  );

  const branchRoots = roots.filter((r) => !r.isStandalone);
  const standaloneRoots = roots.filter((r) => r.isStandalone);
  const deepBranchRoots = branchRoots.filter(
    (r) => r.maxSubtreeDepth >= DEEP_THRESHOLD_DEPTH
  );

  return {
    totalNodes: allNodes.length,
    activeCount: allNodes.filter((n) => n.status === "active").length,
    candidateCount: allNodes.filter((n) => n.status === "candidate").length,
    retiredCount: allNodes.filter((n) => n.status === "retired").length,
    branchRootsCount: branchRoots.length,
    deepBranchRootsCount: deepBranchRoots.length,
    standaloneCount: standaloneRoots.length,
    maxDepth,
    maxLevels: allNodes.length ? maxDepth + 1 : 0,
    avgLevels: allNodes.length ? Number((avgDepth + 1).toFixed(1)) : 0,
    deepCount: allNodes.filter((n) => n.isDeep).length,
    hollowWrapperCount: allNodes.filter((n) => n.isHollowWrapper).length,
    inversionCount: allNodes.filter((n) => n.isTopicInversion).length,
    depthHistogram,
  };
}

export function computeIcicleLayout(
  roots,
  {
    containerWidth = 740,
    height = 570,
    minColWidth = 58,
    metric = "concepts",
    focusNode = null,
    scope = "auto",
    minRenderHeight = 3.5,
  } = {}
) {
  const headerHeight = 30;
  const padX = 4;
  const padBottom = 6;
  const colGap = 3;
  const rowGap = 1.5;

  const branchRoots = roots.filter((r) => !r.isStandalone);
  const standaloneNodes = roots.filter((r) => r.isStandalone);
  const deepBranchRoots = branchRoots.filter(
    (r) => r.maxSubtreeDepth >= DEEP_THRESHOLD_DEPTH
  );

  let effectiveScope = scope;
  if (effectiveScope === "auto") {
    effectiveScope =
      branchRoots.length > 20 && deepBranchRoots.length > 0
        ? "deep"
        : branchRoots.length > 20
          ? "top12"
          : "all";
  }

  let activeRoots;
  let hiddenBranchCount = 0;
  let hiddenBranchNodes = 0;

  if (focusNode) {
    activeRoots = [focusNode];
  } else if (effectiveScope === "deep" && deepBranchRoots.length > 0) {
    activeRoots = deepBranchRoots;
    const shownIds = new Set(activeRoots.map((r) => r.id));
    const hidden = branchRoots.filter((r) => !shownIds.has(r.id));
    hiddenBranchCount = hidden.length;
    hiddenBranchNodes = hidden.reduce((s, r) => s + 1 + r.descendantCount, 0);
  } else if (effectiveScope === "top12" && branchRoots.length > 12) {
    activeRoots = branchRoots.slice(0, 12);
    const hidden = branchRoots.slice(12);
    hiddenBranchCount = hidden.length;
    hiddenBranchNodes = hidden.reduce((s, r) => s + 1 + r.descendantCount, 0);
  } else {
    activeRoots = branchRoots.length > 0 ? branchRoots : standaloneNodes;
  }

  const showStandaloneInFooter =
    !focusNode && branchRoots.length > 0 && standaloneNodes.length > 0;
  const hasFooterSummary =
    !focusNode && (showStandaloneInFooter || hiddenBranchCount > 0);

  const minDepth = focusNode ? focusNode.depth : 0;
  let maxDepth = minDepth;

  function findMaxDepth(node) {
    if (node.depth > maxDepth) {
      maxDepth = node.depth;
    }
    for (const c of node.children) {
      findMaxDepth(c);
    }
  }
  for (const r of activeRoots) {
    findMaxDepth(r);
  }

  const numCols = Math.max(1, maxDepth - minDepth + 1);
  const minTotalWidth =
    padX * 2 + numCols * minColWidth + colGap * Math.max(0, numCols - 1);
  const width = Math.max(containerWidth, minTotalWidth);
  const colWidth =
    (width - padX * 2 - colGap * Math.max(0, numCols - 1)) / numCols;

  const footerHeight = hasFooterSummary ? 32 : 0;
  const footerGap = hasFooterSummary ? 8 : 0;
  const usableHeight =
    height - headerHeight - padBottom - footerHeight - footerGap;

  const weightCache = new Map();
  function weightOf(node) {
    if (weightCache.has(node.id)) {
      return weightCache.get(node.id);
    }
    const w =
      node.children.length === 0
        ? metric === "topics"
          ? Math.max(1, node.topics_count)
          : 1
        : node.children.reduce((s, c) => s + weightOf(c), 0);
    weightCache.set(node.id, w);
    return w;
  }

  const totalWeight = Math.max(
    1,
    activeRoots.reduce((sum, r) => sum + weightOf(r), 0)
  );

  const rects = [];

  function place(node, yStart, spanHeight) {
    if (spanHeight < minRenderHeight && node.depth > minDepth) {
      return;
    }

    const colIndex = node.depth - minDepth;
    const x = padX + colIndex * (colWidth + colGap);
    const h = Math.max(2, spanHeight - rowGap);

    rects.push({
      node,
      x,
      y: yStart,
      w: colWidth,
      h,
      colIndex,
      showLabel: h >= 11.5,
      isCompactLabel: h < 16,
      showMeta: h >= 28 && colWidth >= 88,
    });

    if (node.children.length > 0) {
      const myWeight = weightOf(node);
      let cursorY = yStart;
      for (const child of node.children) {
        const childSpan = (weightOf(child) / myWeight) * spanHeight;
        place(child, cursorY, childSpan);
        cursorY += childSpan;
      }
    }
  }

  let cursorY = headerHeight;
  for (const r of activeRoots) {
    const span = (weightOf(r) / totalWeight) * usableHeight;
    place(r, cursorY, span);
    cursorY += span;
  }

  const columns = Array.from({ length: numCols }, (_, i) => {
    const depth = minDepth + i;
    return {
      colIndex: i,
      depth,
      level: depth + 1,
      x: padX + i * (colWidth + colGap),
      w: colWidth,
      isDeep: depth >= DEEP_THRESHOLD_DEPTH,
    };
  });

  let thresholdX = null;
  const firstDeepCol = columns.find((c) => c.depth === DEEP_THRESHOLD_DEPTH);
  if (firstDeepCol && firstDeepCol.colIndex > 0) {
    thresholdX = firstDeepCol.x - colGap / 2;
  }

  return {
    width: Math.round(width),
    height,
    headerHeight,
    columns,
    rects,
    thresholdX,
    footerMeta: hasFooterSummary
      ? {
          x: padX,
          y: headerHeight + usableHeight + footerGap,
          w: Math.round(width) - padX * 2,
          h: footerHeight,
          hiddenBranchCount,
          hiddenBranchNodes,
          standaloneCount: showStandaloneInFooter ? standaloneNodes.length : 0,
        }
      : null,
    effectiveScope,
    isHorizontallyScrollable: width > containerWidth + 4,
  };
}
