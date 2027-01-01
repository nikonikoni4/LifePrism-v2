import '@testing-library/jest-dom/vitest';

// jsdom has no modal top layer. Keep the native open/close contract available
// to every component test. Focus trapping and Escape are tested in Electron.
if (typeof HTMLDialogElement !== 'undefined') {
  HTMLDialogElement.prototype.showModal ??= function () {
    this.open = true;
  };
  HTMLDialogElement.prototype.close ??= function (value?: string) {
    if (!this.open) return;
    if (value !== undefined) this.returnValue = value;
    this.open = false;
    this.dispatchEvent(new Event('close'));
  };
}
