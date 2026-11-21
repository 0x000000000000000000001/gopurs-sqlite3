// Native-only package. These declarations let the PureScript frontend check
// foreign exports; executable implementations are in SQLite3.go.
const nativeOnly = () => { throw new Error("Database.SQLite3 requires the gopurs Go backend"); };
export const openImpl = nativeOnly;
export const closeImpl = nativeOnly;
export const executeImpl = nativeOnly;
export const queryImpl = nativeOnly;
export const beginImpl = nativeOnly;
export const commitImpl = nativeOnly;
export const rollbackImpl = nativeOnly;
export const executeTransactionImpl = nativeOnly;
export const queryTransactionImpl = nativeOnly;
const sqlNull = null;
export { sqlNull as null };
export const integerTextImpl = nativeOnly;
export const integer64Impl = nativeOnly;
