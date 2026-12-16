.pragma library

// Squarified treemap layout (Bruls, Huizing, van Wijk 2000).
// Produces balanced, near-square blocks that animate cleanly in QML when
// switching metrics (RAM, CPU, GPU, Disk I/O) or freezing/killing apps.

function worstAspect(row, side, totalArea) {
  if (row.length === 0 || side <= 0) return Infinity
  var s = 0
  var rmin = Infinity
  var rmax = 0
  for (var i = 0; i < row.length; i++) {
    var a = row[i]._area
    s += a
    if (a < rmin) rmin = a
    if (a > rmax) rmax = a
  }
  if (s <= 0 || rmin <= 0) return Infinity
  var s2 = s * s
  var side2 = side * side
  return Math.max((side2 * rmax) / s2, s2 / (side2 * rmin))
}

function layoutRow(row, rect, out) {
  var rowArea = 0
  for (var i = 0; i < row.length; i++) rowArea += row[i]._area
  if (rowArea <= 0) return

  if (rect.w >= rect.h) {
    // Lay out vertically along the left edge
    var colW = rect.h > 0 ? (rowArea / rect.h) : 0
    var cy = rect.y
    for (var j = 0; j < row.length; j++) {
      var h = colW > 0 ? (row[j]._area / colW) : 0
      out.push({
        key: row[j].key,
        item: row[j],
        x: rect.x,
        y: cy,
        w: colW,
        h: h
      })
      cy += h
    }
    rect.x += colW
    rect.w = Math.max(0, rect.w - colW)
  } else {
    // Lay out horizontally along the top edge
    var rowH = rect.w > 0 ? (rowArea / rect.w) : 0
    var cx = rect.x
    for (var k = 0; k < row.length; k++) {
      var w = rowH > 0 ? (row[k]._area / rowH) : 0
      out.push({
        key: row[k].key,
        item: row[k],
        x: cx,
        y: rect.y,
        w: w,
        h: rowH
      })
      cx += w
    }
    rect.y += rowH
    rect.h = Math.max(0, rect.h - rowH)
  }
}

function compute(items, x, y, w, h) {
  var out = []
  if (!Array.isArray(items) || items.length === 0 || w <= 2 || h <= 2) return out

  var totalArea = w * h
  var totalWeight = 0
  var list = []
  for (var i = 0; i < items.length; i++) {
    var weight = Math.max(0.0001, Number(items[i].weight || 0))
    totalWeight += weight
    list.push({
      key: items[i].key,
      data: items[i],
      _w: weight,
      _area: 0
    })
  }
  if (totalWeight <= 0) return out

  list.sort(function (a, b) { return b._w - a._w })
  for (var j = 0; j < list.length; j++) {
    list[j]._area = (list[j]._w / totalWeight) * totalArea
  }

  var rect = { x: x, y: y, w: w, h: h }
  var row = []
  var idx = 0

  while (idx < list.length) {
    var next = list[idx]
    var shortSide = Math.min(rect.w, rect.h)
    if (shortSide <= 0) break

    if (row.length === 0) {
      row.push(next)
      idx++
      continue
    }

    var curWorst = worstAspect(row, shortSide, totalArea)
    var candidate = row.concat([next])
    var newWorst = worstAspect(candidate, shortSide, totalArea)

    if (newWorst <= curWorst) {
      row = candidate
      idx++
    } else {
      layoutRow(row, rect, out)
      row = []
    }
  }

  if (row.length > 0) {
    layoutRow(row, rect, out)
  }

  return out
}
