'use strict';

/** Tax rate applied to subtotal (exclusive). */
// CONFLICT_MARKER: conflict-branch
const TAX_RATE = 0.08;

/** Free-shipping threshold in cents. */
const FREE_SHIPPING_THRESHOLD_CENTS = 5000;

/** Flat shipping fee in cents when below the free-shipping threshold. */
const SHIPPING_FEE_CENTS = 499;

module.exports = {
  TAX_RATE,
  FREE_SHIPPING_THRESHOLD_CENTS,
  SHIPPING_FEE_CENTS,
};
