export function toBits(id) {
  return BigInt(`0x${id}`).toString(2).padStart(id.length * 4, "0");
}

// One edge per populated prefix. A branch ends at the shortest prefix that
// belongs to a single ID, like the leaves in the Kademlia paper.
export function prefixTree(ids) {
  const edges = [];

  function grow(parent, members) {
    for (const bit of "01") {
      const prefix = parent + bit;
      const inside = members.filter(({ bits }) => bits.startsWith(prefix));
      if (inside.length === 0) continue;
      const leaf = inside.length === 1 ? inside[0].id : null;
      edges.push({ prefix, leaf });
      if (!leaf) grow(prefix, inside);
    }
  }

  grow("", [...new Set(ids)].map((id) => ({ id, bits: toBits(id) })));
  return edges;
}

// The middle of the arc that holds every ID with this prefix.
export function prefixFraction(prefix) {
  if (prefix === "") return 0.5;
  return (parseInt(prefix, 2) + 0.5) / 2 ** prefix.length;
}

// The bucket a node keeps this branch in, or null on the node's own path.
export function branchBucket(prefix, bits) {
  for (let index = 0; index < prefix.length; index += 1) {
    if (prefix[index] !== bits[index]) return index;
  }
  return null;
}
