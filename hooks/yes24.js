// Feature epochs keep queued calls from a disabled detector from resurfacing
// after it is enabled again. Frida invocation properties such as `context`
// are reserved: all per-call variables below use the y24 prefix.
var y24Options = typeof Y24_OPTIONS === 'undefined' ? {pdf: true, epub: true} : Y24_OPTIONS;
var y24Settings = {pdf: !!y24Options.pdf, epub: !!y24Options.epub};
var y24Epochs = {pdf: 0, epub: 0};
var y24Contexts = Object.create(null);

function y24Enabled(format) { return y24Settings[format]; }
function y24State(pointer) {
    var key = pointer.toString();
    if (!y24Contexts[key]) y24Contexts[key] = {generation: 0, operation: null};
    return {key: key, state: y24Contexts[key]};
}
function y24Operation(ref, initialized) {
    if (ref.state.operation === null) {
        ref.state.operation = {
            id: ref.key + ':' + ref.state.generation++, context: ref.key,
            chunks: 0, initialized: initialized, format: null,
            epoch: null, sent: false, discarded: false
        };
    }
    return ref.state.operation;
}
function y24Payload(operation, event) {
    return {event: event, operation_id: operation.id, context: operation.context,
        started_at_init: operation.initialized, format: operation.format,
        feature_epoch: operation.epoch, chunks: operation.chunks};
}
function y24End(operation, success, reason, error) {
    if (!operation.sent) return;
    var payload = y24Payload(operation, 'decryption_end');
    payload.success = success;
    payload.reason = reason;
    if (error) payload.capture_error = error;
    send(payload);
}
function y24Output(operation, stage, output, length) {
    if (operation.discarded || length <= 0) return;
    if (operation.format === null) {
        var prefix = output.readByteArray(Math.min(length, 4));
        var bytes = new Uint8Array(prefix);
        operation.format = bytes.length === 4 && bytes[0] === 37 && bytes[1] === 80 && bytes[2] === 68 && bytes[3] === 70 ? 'pdf' : 'epub';
        operation.epoch = y24Epochs[operation.format];
    }
    if (!y24Enabled(operation.format) || operation.epoch !== y24Epochs[operation.format]) {
        operation.discarded = true;
        return;
    }
    if (!operation.sent) {
        var begin = y24Payload(operation, 'decrypted_data');
        begin.stage = 'begin'; begin.chunk_index = 0; begin.size = 0;
        send(begin, null);
        operation.sent = true;
    }
    var data = output.readByteArray(length);
    operation.chunks++;
    var payload = y24Payload(operation, 'decrypted_data');
    payload.stage = stage; payload.chunk_index = operation.chunks; payload.size = length;
    send(payload, data);
}

// PDF stays a one-call path: inspect each Update buffer independently and
// forward that exact buffer to the existing Python PDF handler. Never join it
// to Final output or wait for an EVP lifecycle boundary.
function y24PdfOutput(operation, output, length) {
    if (length < 4) return false;
    var bytes = new Uint8Array(output.readByteArray(4));
    if (bytes[0] !== 37 || bytes[1] !== 80 || bytes[2] !== 68 || bytes[3] !== 70) return false;
    operation.format = 'pdf';
    operation.discarded = true;
    if (y24Settings.pdf) {
        send({event: 'decrypted_data', format: 'pdf', feature_epoch: y24Epochs.pdf,
            stage: 'update', size: length}, output.readByteArray(length));
    }
    return true;
}

rpc.exports.configure = function (pdf, epub) {
    ['pdf', 'epub'].forEach(function (format) {
        var value = format === 'pdf' ? !!pdf : !!epub;
        if (y24Settings[format] !== value) {
            y24Settings[format] = value;
            y24Epochs[format]++;
            Object.keys(y24Contexts).forEach(function (key) {
                var operation = y24Contexts[key].operation;
                if (operation && operation.format === format) {
                    y24End(operation, false, 'feature_changed');
                    operation.discarded = true;
                }
            });
        }
    });
    return {pdf_enabled: y24Settings.pdf, epub_enabled: y24Settings.epub,
        pdf_epoch: y24Epochs.pdf, epub_epoch: y24Epochs.epub};
};

try {
    var framework = Module.load('/Applications/YES24_eBook.app/Contents/Frameworks/UnDrmClientFramework.framework/Versions/A/UnDrmClientFramework');
    var attached = [];
    Interceptor.attach(framework.getExportByName('EVP_DecryptUpdate'), {
        onEnter: function (args) {
            if (!y24Settings.pdf && !y24Settings.epub) return;
            var ref = y24State(args[0]);
            this.y24State = ref.state;
            this.y24Operation = y24Operation(ref, false);
            this.y24Output = args[1]; this.y24Length = args[2];
        },
        onLeave: function (retval) {
            var operation = this.y24Operation;
            if (!operation) return;
            if (retval.toInt32() !== 1) {
                y24End(operation, false, 'update_failed');
                this.y24State.operation = null;
                return;
            }
            try {
                var length = this.y24Length.readS32();
                if (y24PdfOutput(operation, this.y24Output, length)) return;
                if (!operation.discarded) y24Output(operation, 'update', this.y24Output, length);
            }
            catch (e) { y24End(operation, false, 'update_output_read_failed', e.message); operation.discarded = true; }
        }
    });
    attached.push('EVP_DecryptUpdate');

    var initAddress = null;
    var initName = 'EVP_DecryptInit_ex';
    try { initAddress = framework.getExportByName(initName); }
    catch (_) {
        initName = 'EVP_DecryptInit';
        try { initAddress = framework.getExportByName(initName); } catch (_) {}
    }
    if (initAddress) {
        Interceptor.attach(initAddress, {
            onEnter: function (args) { this.y24Pointer = args[0]; },
            onLeave: function (retval) {
                if (retval.toInt32() !== 1) return;
                var key = this.y24Pointer.toString();
                if (!y24Settings.pdf && !y24Settings.epub) { delete y24Contexts[key]; return; }
                var ref = y24State(this.y24Pointer);
                if (ref.state.operation) y24End(ref.state.operation, false, 'context_reinitialized');
                ref.state.operation = null;
                y24Operation(ref, true);
            }
        });
        attached.push(initName);
    }
    Interceptor.attach(framework.getExportByName('EVP_DecryptFinal_ex'), {
        onEnter: function (args) {
            var key = args[0].toString();
            if (!y24Settings.pdf && !y24Settings.epub) {
                delete y24Contexts[key]; return;
            }
            // Enabling a detector between Update and Final must not turn the
            // final tail into a new resource. Init or Update must have been
            // observed, even when that Update produced zero output bytes.
            var state = y24Contexts[key];
            if (!state || state.operation === null) return;
            this.y24State = state;
            this.y24Operation = state.operation;
            this.y24Output = args[1]; this.y24Length = args[2];
        },
        onLeave: function (retval) {
            var operation = this.y24Operation;
            if (!operation) return;
            try {
                if (!operation.discarded) {
                    var success = retval.toInt32() === 1;
                    if (success) y24Output(operation, 'final', this.y24Output, this.y24Length.readS32());
                    y24End(operation, success, success ? 'final_success' : 'final_failed');
                }
            } catch (e) { y24End(operation, false, 'final_output_read_failed', e.message); }
            this.y24State.operation = null;
        }
    });
    attached.push('EVP_DecryptFinal_ex');
    send({event: 'hook_status', ready: true, message: attached.join(' + ') + ' 연결 완료'});
} catch (e) {
    send({event: 'hook_status', ready: false, message: '후킹 초기화 실패: ' + e.message});
}
