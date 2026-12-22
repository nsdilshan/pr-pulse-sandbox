'use strict';

const {
  TAX_RATE,
  FREE_SHIPPING_THRESHOLD_CENTS,
  SHIPPING_FEE_CENTS,
} = require('./config');

/**
 * Tiny in-memory shopping cart used as fixture code for PR Pulse scenarios.
 * Intentional bugs are introduced on scenario branches so the AI agent has
 * real failing tests / review comments to address.
 */
// BEHIND_MARKER: behind-branch
class Cart {
  constructor() {
    /** @type {Map<string, { id: string, name: string, unitPriceCents: number, qty: number }>} */
    this.items = new Map();
  }

  /**
   * @param {{ id: string, name: string, unitPriceCents: number }} product
   * @param {number} [qty=1]
   */
  addItem(product, qty = 1) {
    if (!product || typeof product.id !== 'string' || !product.id) {
      throw new Error('product.id is required');
    }
    if (!Number.isInteger(qty) || qty < 1) {
      throw new Error('qty must be a positive integer');
    }
    if (!Number.isInteger(product.unitPriceCents) || product.unitPriceCents < 0) {
      throw new Error('unitPriceCents must be a non-negative integer');
    }

    const existing = this.items.get(product.id);
    if (existing) {
      existing.qty += qty;
      return existing;
    }

    const entry = {
      id: product.id,
      name: product.name || product.id,
      unitPriceCents: product.unitPriceCents,
      qty,
    };
    this.items.set(product.id, entry);
    return entry;
  }

  /**
   * @param {string} productId
   * @param {number} qty
   */
  updateQty(productId, qty) {
    if (!this.items.has(productId)) {
      throw new Error(`Unknown product: ${productId}`);
    }
    if (!Number.isInteger(qty) || qty < 0) {
      throw new Error('qty must be a non-negative integer');
    }
    if (qty === 0) {
      this.items.delete(productId);
      return null;
    }
    const entry = this.items.get(productId);
    entry.qty = qty;
    return entry;
  }

  /** @returns {number} */
  itemCount() {
    let total = 0;
    for (const entry of this.items.values()) {
      total += entry.qty;
    }
    return total;
  }

  /** @returns {number} Subtotal in cents before tax and shipping. */
  subtotalCents() {
    let total = 0;
    for (const entry of this.items.values()) {
      total += entry.unitPriceCents * entry.qty;
    }
    return total;
  }

  /** @returns {number} Tax in cents (rounded to nearest cent). */
  taxCents() {
    return Math.round(this.subtotalCents() * TAX_RATE);
  }

  /** @returns {number} Shipping fee in cents. */
  shippingCents() {
    const subtotal = this.subtotalCents();
    if (subtotal === 0) return 0;
    if (subtotal >= FREE_SHIPPING_THRESHOLD_CENTS) return 0;
    return SHIPPING_FEE_CENTS;
  }

  /** @returns {number} Grand total in cents. */
  totalCents() {
    return this.subtotalCents() + this.taxCents() + this.shippingCents();
  }

  clear() {
    this.items.clear();
  }
}

module.exports = { Cart };
