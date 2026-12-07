// Lay out the same number of seats per unit of arc on each concentric row.
export function hemicycleSeats(total, cx, cy) {
  const radii = []
  let capacity = 0
  for (let radius = 70; radius <= 190 && capacity < total; radius += 20) {
    radii.push(radius)
    capacity += Math.floor(Math.PI * radius / 16)
  }

  const totalRadius = radii.reduce((sum, radius) => sum + radius, 0)
  const seats = []
  let cumulativeRadius = 0
  for (const radius of radii) {
    cumulativeRadius += radius
    const count = Math.round(total * cumulativeRadius / totalRadius) - seats.length
    for (let i = 0; i < count; i++) {
      const angle = Math.PI * (i + 0.5) / count
      seats.push({ x: cx + radius * Math.cos(angle), y: cy - radius * Math.sin(angle), angle, radius })
    }
  }
  // Party allotments occupy consecutive angular sectors from left to right.
  return seats.sort((a, b) => b.angle - a.angle || a.radius - b.radius)
}

// Bound each seat's pointer area, then clip it at the halfway line to each
// nearby seat. The resulting SVG polygons share their edges at party borders.
export function seatHitPolygon(seat, seats) {
  const reach = 15
  const { x, y } = seat
  let polygon = [[x - reach, y - reach], [x + reach, y - reach], [x + reach, y + reach], [x - reach, y + reach]]

  for (const other of seats) {
    const dx = other.x - x, dy = other.y - y
    const distanceSquared = dx * dx + dy * dy
    if (other === seat || distanceSquared > 8 * reach * reach) continue

    const side = ([px, py]) => (px - x) * dx + (py - y) * dy - distanceSquared / 2
    const clipped = []
    let start = polygon[polygon.length - 1]
    let startSide = side(start)
    for (const end of polygon) {
      const endSide = side(end)
      if ((startSide <= 0) !== (endSide <= 0)) {
        const fraction = startSide / (startSide - endSide)
        clipped.push([start[0] + fraction * (end[0] - start[0]), start[1] + fraction * (end[1] - start[1])])
      }
      if (endSide <= 0) clipped.push(end)
      start = end
      startSide = endSide
    }
    polygon = clipped
  }
  return polygon
}
