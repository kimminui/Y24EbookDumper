// Tells which book a PDF window of the viewer is about to show. It makes the window with a record of the
// book (-[PDFViewer initWithNibName:bundle:bookInfo:]) and decrypts the file after that; only its title and author are read here, nothing is changed or called
// besides those two getters. Kept apart from hooks/yes24.js, so a failure here cannot stop a book from being saved.
(function () {
    function native(name, result, args) { return new NativeFunction(Module.getGlobalExportByName(name), result, args); }
    try {
        var getClass = native('objc_getClass', 'pointer', ['pointer']);
        var classOf = native('object_getClass', 'pointer', ['pointer']);
        var superOf = native('class_getSuperclass', 'pointer', ['pointer']);
        var method = native('class_getInstanceMethod', 'pointer', ['pointer', 'pointer']);
        var code = native('method_getImplementation', 'pointer', ['pointer']);
        var selector = native('sel_registerName', 'pointer', ['pointer']);
        var call = native('objc_msgSend', 'pointer', ['pointer', 'pointer']);
        var sel = function (name) { return selector(Memory.allocUtf8String(name)); };
        var cls = function (name) { return getClass(Memory.allocUtf8String(name)); };
        var isKind = function (object, wanted) {
            for (var c = classOf(object); !c.isNull(); c = superOf(c)) if (c.equals(wanted)) return true;
            return false;
        };
        var viewer = cls('PDFViewer'), string = cls('NSString'), utf8 = sel('UTF8String');
        var getters = {title: sel('title'), author: sel('authorName')};
        var text = function (object, getter) {
            if (method(classOf(object), getter).isNull()) return '';
            var value = call(object, getter);
            if (value.isNull() || !isKind(value, string)) return '';
            var bytes = call(value, utf8);
            return bytes.isNull() ? '' : bytes.readUtf8String();
        };
        var maker = viewer.isNull() ? NULL : method(viewer, sel('initWithNibName:bundle:bookInfo:'));
        if (maker.isNull()) throw new Error('PDFViewer 없음');
        Interceptor.attach(code(maker), {
            onEnter: function (args) {
                try {
                    var record = args[4];      // after self, the selector, the nib's name and its bundle
                    if (!isKind(args[0], viewer) || record.isNull()) return;
                    send({event: 'book', title: text(record, getters.title), author: text(record, getters.author)});
                } catch (e) { send({event: 'book_error', message: e.message}); }
            }
        });
        send({event: 'book_ready'});
    } catch (e) { send({event: 'book_error', message: e.message}); }
})();
