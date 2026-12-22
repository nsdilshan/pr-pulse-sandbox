'use strict';

const { describe, it } = require('node:test');
const assert = require('node:assert/strict');
const { Cart } = require('../src/cart');
const {
  FREE_SHIPPING_THRESHOLD_CENTS,
  SHIPPING_FEE_CENTS,
} = require('../src/config');

describe('Cart', () => {
  it('starts empty', () => {
    const cart = new Cart();
    assert.equal(cart.itemCount(), 0);
    assert.equal(cart.subtotalCents(), 0);
    assert.equal(cart.totalCents(), 0);
  });

  it('adds items and sums quantities', () => {
    const cart = new Cart();
    cart.addItem({ id: 'sku-a', name: 'Widget', unitPriceCents: 1000 }, 2);
    cart.addItem({ id: 'sku-a', name: 'Widget', unitPriceCents: 1000 }, 1);
    assert.equal(cart.itemCount(), 3);
    assert.equal(cart.subtotalCents(), 3000);
  });

  it('rejects invalid qty', () => {
    const cart = new Cart();
    assert.throws(() => cart.addItem({ id: 'x', unitPriceCents: 100 }, 0));
    assert.throws(() => cart.addItem({ id: 'x', unitPriceCents: 100 }, -1));
  });

  it('computes tax as 8% of subtotal', () => {
    const cart = new Cart();
    cart.addItem({ id: 'sku-a', name: 'Widget', unitPriceCents: 1000 }, 1);
    assert.equal(cart.taxCents(), 80);
  });

  it('applies shipping below the free-shipping threshold', () => {
    const cart = new Cart();
    cart.addItem(
      { id: 'sku-a', name: 'Widget', unitPriceCents: FREE_SHIPPING_THRESHOLD_CENTS - 1 },
      1,
    );
    assert.equal(cart.shippingCents(), SHIPPING_FEE_CENTS);
  });

  it('waives shipping at the free-shipping threshold', () => {
    const cart = new Cart();
    cart.addItem(
      { id: 'sku-a', name: 'Widget', unitPriceCents: FREE_SHIPPING_THRESHOLD_CENTS },
      1,
    );
    assert.equal(cart.shippingCents(), 0);
  });

  it('totals subtotal + tax + shipping', () => {
    const cart = new Cart();
    cart.addItem({ id: 'sku-a', name: 'Widget', unitPriceCents: 1000 }, 1);
    // 1000 + 80 tax + 499 shipping
    assert.equal(cart.totalCents(), 1579);
  });

  it('updateQty(0) removes the item', () => {
    const cart = new Cart();
    cart.addItem({ id: 'sku-a', name: 'Widget', unitPriceCents: 1000 }, 2);
    cart.updateQty('sku-a', 0);
    assert.equal(cart.itemCount(), 0);
  });
  it('sandbox intentional failure - free shipping math', () => {
    // Intentionally wrong expectation so CI fails for PR Pulse Fix CI scenarios.
    const cart = new Cart();
    cart.addItem({ id: 'sku-b', name: 'Gadget', unitPriceCents: 1000 }, 1);
    assert.equal(cart.shippingCents(), 0, 'sandbox intentional failure');
  });
});
