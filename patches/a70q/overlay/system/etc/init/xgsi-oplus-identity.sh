#!/system/bin/sh
name=""
for p in ro.product.vendor.marketname ro.product.marketname ro.vendor.product.display \
         ro.product.vendor.model ro.product.odm.model ro.product.vendor.name; do
    value=$(getprop "$p")
    case "$(echo "$value" | tr 'A-Z' 'a-z')" in
        ""|unknown|"unknown device"|none) continue ;;
    esac
    name="$value"
    break
done
[ -n "$name" ] || exit 0
for p in ro.vendor.oplus.market.name ro.vendor.oplus.market.enname; do
    [ -z "$(getprop $p)" ] && setprop "$p" "$name"
done
echo "XGSI: oplus market name = $name" > /dev/kmsg
