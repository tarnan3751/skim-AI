/*
 * marked uses two built-ins that WebKit only gained with Safari 15.4, while
 * the typesetter runs on macOS 11 and later. Its syntax needs Safari 15
 * (private methods); on an older WebKit marked does not load at all and
 * page.js reports the page as failed.
 */
(function () {
    'use strict';
    function at(index) {
        var length = this.length >>> 0;
        var i = Math.trunc(Number(index)) || 0;
        if (i < 0)
            i += length;
        return i < 0 || i >= length ? undefined : this[i];
    }
    [Array.prototype, String.prototype].forEach(function (proto) {
        if (typeof proto.at !== 'function')
            Object.defineProperty(proto, 'at', { value: at, writable: true, configurable: true, enumerable: false });
    });
    if (typeof Object.hasOwn !== 'function') {
        Object.defineProperty(Object, 'hasOwn', {
            value: function (object, key) { return Object.prototype.hasOwnProperty.call(Object(object), key); },
            writable: true, configurable: true, enumerable: false
        });
    }
})();
