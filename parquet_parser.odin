package soda

import cq "carquet_bindings"
import "core:strings"
import "core:log"

// Only use in single threaded mode.
@(private="file")
ERROR_OBJ :Maybe(cq.carquet_error)= nil

Reader :: struct {
    _reader: ^cq.carquet_reader,
}

// TODO: return better errors not just wrappers around the lib we are current
// using. The lib can change and when it does users should not be dependent on
// carquet, but soda.
Error :: Maybe(cq.carquet_error)

@(init)
init_carquet_reader :: proc "contextless" () {
    if ERROR_OBJ == nil {
        err := cq.carquet_error{}
        cq.carquet_error_init(&err)
        ERROR_OBJ = err
    }
}

reader_open :: proc(filename: string, options: ^cq.carquet_reader_options_t) -> (Reader, Error) {
    // We assume that the object has been initialized.
    err, _ := ERROR_OBJ.?

    cfilename := strings.clone_to_cstring(filename, context.temp_allocator)
    reader := cq.carquet_reader_open(cfilename, options, &err)
    if reader == nil { 
        log.errorf("reader_open: unable to open %q.", filename)
        log.debugf("reader_open: carquet error %v: %s", err.code, cstring(cast([^]u8)&err.message[0]))
        returned_err := cq.carquet_error{}
	      cq.carquet_error_copy(&returned_err, &err)
        return  Reader{reader}, returned_err
    }
    return Reader{reader}, nil
}

@private
read_metadata :: proc(reader: ^cq.carquet_reader_t) -> map[string]string {

    n_entries := cq.carquet_reader_num_metadata(reader)
    metadata := make(map[string]string)

    key :cstring= nil
    value :cstring= nil
    for index in 0..<n_entries {
        status := cq.carquet_reader_get_metadata(reader, index, &key, &value)
        
        #partial switch status {
        case .OK:
            metadata[strings.clone_from_cstring(key)] = strings.clone_from_cstring(value)
        case .ERROR_INVALID_METADATA:
            log.warnf("read_parquet: skipping invalid metadata entry %v.", index)
            log.debugf("read_parquet: carquet metadata status %v", status)
        case:
            log.warnf("read_parquet: unexpected error reading metadata entry %v, entry skipped.", index)
            log.debugf("read_parquet: carquet metadata status %v", status)
        }

    }
    return metadata
}

// NOTE: we are assuming there is no nulls in the data
read_parquet :: proc(filename: string, allocator:= context.allocator) -> (dataframe: DataFrame, metadata: map[string]string, error: Error){
    reader := reader_open(filename, nil) or_return
    defer cq.carquet_reader_close(reader._reader)

    err, _ := ERROR_OBJ.?

    n_columns := cq.carquet_reader_num_columns(reader._reader)
    n_rows := cq.carquet_reader_num_rows(reader._reader)
    schema := cq.carquet_reader_schema(reader._reader)

    n_row_groups := cq.carquet_reader_num_row_groups(reader._reader)

    metadata = read_metadata(reader._reader)

    data := make(map[string]Column)
    for column_index in 0..<n_columns {
        c_column_name := cq.carquet_schema_column_name(schema, column_index)
        column_name := strings.clone_from_cstring(c_column_name, allocator)
        cq_physical_type := cq.carquet_schema_column_type(schema, column_index)

        #partial switch cq_physical_type {
        case .DOUBLE: {
            buf := make([dynamic]f64, n_rows, n_rows, allocator)
            data[column_name] = buf
        }
        case .INT64: {
            buf := make([dynamic]int, n_rows, n_rows, allocator)
            data[column_name] = buf
        }
        case .BYTE_ARRAY: {
            buf := make([dynamic]string, n_rows, n_rows, allocator)
            data[column_name] = buf
        }
        case .BOOLEAN: {
            buf := make([dynamic]bool, n_rows, n_rows, allocator)
            data[column_name] = buf
        }
        }
    }

    offset := 0
    rg_meta: cq.carquet_row_group_metadata
    for row_group in 0..<n_row_groups {
        for column_index in 0..<n_columns {
            col_reader := cq.carquet_reader_get_column(reader._reader, row_group, column_index, &err)
            defer cq.carquet_column_reader_free(col_reader)

            if col_reader == nil {
                log.errorf("read_parquet: unable to read column %v of %q.", column_index, filename)
                log.debugf("read_parquet: carquet error %v: %s", err.code, cstring(cast([^]u8)&err.message[0]))
                break
            }

            c_column_name := cq.carquet_schema_column_name(schema, column_index)
            column_name := strings.clone_from_cstring(c_column_name, context.temp_allocator)

            cq_physical_type := cq.carquet_schema_column_type(schema, column_index)
            #partial switch cq_physical_type {
            case .DOUBLE: {
                buf := data[column_name].([dynamic]f64)[offset:]
                if !read_batch(col_reader, buf) {
                    log.errorf("read_parquet: failed to read column %q.", column_name)
                    return dataframe, metadata, error
                }

            }
            case .INT64: {
                buf := data[column_name].([dynamic]int)[offset:]
                if !read_batch(col_reader, buf) {
                    log.errorf("read_parquet: failed to read column %q.", column_name)
                    return dataframe, metadata, error
                }
            }
            case .BYTE_ARRAY: {
                buf := data[column_name].([dynamic]string)[offset:]
                if !read_batch(col_reader, buf) {
                    log.errorf("read_parquet: failed to read column %q.", column_name)
                    return dataframe, metadata, error
                }

                for i in 0..< len(buf) {
                    buf[i]  = strings.clone(buf[i], allocator)
                }
            }
            case .BOOLEAN: {
                buf := data[column_name].([dynamic]bool)[offset:]
                if !read_batch(col_reader, buf) {
                    log.errorf("read_parquet: failed to read column %q.", column_name)
                    return dataframe, metadata, error
                }
            }
            case: {
                log.warnf("read_parquet: column %q has an unsupported type and was skipped.", column_name)
                log.debugf("read_parquet: unhandled carquet physical type %v", cq_physical_type)
                continue
            }
            }
        }
        if cq.carquet_reader_row_group_metadata(reader._reader, row_group, &rg_meta) != .OK {
            // TODO
            panic("Failed to gather row_group_metadata")
        }
        offset += int(rg_meta.num_rows)
    }

    return DataFrame{ int(n_rows), data }, metadata, nil
}

@private
read_batch :: proc(reader: ^cq.carquet_column_reader_t, buf: []$E) -> (ok: bool) {
    offset :i64= 0
    is_more_data := true
    n_rows := i64(len(buf))
    for is_more_data {
        n := cq.carquet_column_read_batch(reader, raw_data(buf[offset:]), n_rows - offset, nil, nil)
        // TODO: Look into using the following function to retrieve the error
        // cq.carquet_column_read_batch_ex
        offset += n

        switch {
        case n == 0: is_more_data = false
        case n < 0: {
            return false
        }
        }
    }
    return true
}
