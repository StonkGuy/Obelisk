// SPDX-License-Identifier: GPL-3.0-or-later
#include "vd_crypto.h"

#include "vd_wire.h"

#include <CommonCrypto/CommonCryptor.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>

#include <algorithm>
#include <cstring>
#include <stdexcept>

namespace obelisk::vd
{
namespace
{
constexpr char kB64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

int b64_val(unsigned char c)
{
	if (c >= 'A' and c <= 'Z')
		return c - 'A';
	if (c >= 'a' and c <= 'z')
		return 26 + (c - 'a');
	if (c >= '0' and c <= '9')
		return 52 + (c - '0');
	if (c == '+')
		return 62;
	if (c == '/')
		return 63;
	return -1;
}

std::string xml_element(const std::string & xml, const std::string & name)
{
	auto a = xml.find("<" + name + ">");
	if (a == std::string::npos)
		return "";
	a += name.size() + 2;
	auto b = xml.find("</" + name + ">", a);
	return b == std::string::npos ? "" : xml.substr(a, b - a);
}

void push_asn1_len(std::vector<uint8_t> & out, size_t len)
{
	if (len < 0x80)
		out.push_back(uint8_t(len));
	else if (len <= 0xff)
	{
		out.push_back(0x81);
		out.push_back(uint8_t(len));
	}
	else if (len <= 0xffff)
	{
		out.push_back(0x82);
		out.push_back(uint8_t(len >> 8));
		out.push_back(uint8_t(len));
	}
	else
	{
		out.push_back(0x83);
		out.push_back(uint8_t(len >> 16));
		out.push_back(uint8_t(len >> 8));
		out.push_back(uint8_t(len));
	}
}

void push_asn1_int(std::vector<uint8_t> & out, std::span<const uint8_t> big_endian)
{
	size_t i = 0;
	while (i + 1 < big_endian.size() and big_endian[i] == 0)
		++i;
	auto s = big_endian.subspan(i);
	bool need_zero = s.empty() or (s[0] & 0x80) != 0;
	out.push_back(0x02);
	push_asn1_len(out, s.size() + (need_zero ? 1 : 0));
	if (need_zero)
		out.push_back(0x00);
	out.insert(out.end(), s.begin(), s.end());
}

std::optional<std::span<const uint8_t>> parse_asn1_tlv(std::span<const uint8_t> in, uint8_t want_tag, size_t & next)
{
	if (in.size() < 2 or in[0] != want_tag)
		return std::nullopt;
	size_t pos = 1;
	size_t len = 0;
	if ((in[pos] & 0x80) == 0)
		len = in[pos++];
	else
	{
		size_t n = in[pos++] & 0x7f;
		if (n == 0 or n > 3 or pos + n > in.size())
			return std::nullopt;
		for (size_t i = 0; i < n; ++i)
			len = (len << 8) | in[pos++];
	}
	if (pos + len > in.size())
		return std::nullopt;
	next = pos + len;
	return in.subspan(pos, len);
}

std::vector<uint8_t> pkcs1_der_from_components(std::span<const uint8_t> mod, std::span<const uint8_t> exp)
{
	std::vector<uint8_t> inner;
	push_asn1_int(inner, mod);
	push_asn1_int(inner, exp);
	std::vector<uint8_t> der;
	der.reserve(4 + inner.size());
	der.push_back(0x30);
	push_asn1_len(der, inner.size());
	der.insert(der.end(), inner.begin(), inner.end());
	return der;
}

bool parse_pkcs1_public_der(std::span<const uint8_t> der, std::vector<uint8_t> & mod_out, std::vector<uint8_t> & exp_out)
{
	size_t seq_end = 0;
	auto seq = parse_asn1_tlv(der, 0x30, seq_end);
	if (not seq or seq_end != der.size())
		return false;
	size_t off1 = 0, off2 = 0;
	auto mod = parse_asn1_tlv(*seq, 0x02, off1);
	if (not mod)
		return false;
	auto exp = parse_asn1_tlv(seq->subspan(off1), 0x02, off2);
	if (not exp or off1 + off2 != seq->size())
		return false;
	size_t mi = 0;
	while (mi + 1 < mod->size() and (*mod)[mi] == 0)
		++mi;
	size_t ei = 0;
	while (ei + 1 < exp->size() and (*exp)[ei] == 0)
		++ei;
	mod_out.assign(mod->begin() + mi, mod->end());
	exp_out.assign(exp->begin() + ei, exp->end());
	return not mod_out.empty() and not exp_out.empty();
}

struct CFDeleter
{
	void operator()(CFTypeRef r) const
	{
		if (r)
			CFRelease(r);
	}
};
using CFGuard = std::unique_ptr<const void, CFDeleter>;
} // namespace

void random_bytes(std::span<uint8_t> b)
{
	if (b.empty())
		return;
	if (SecRandomCopyBytes(kSecRandomDefault, b.size(), b.data()) != errSecSuccess)
		throw std::runtime_error("vd: SecRandomCopyBytes failed");
}

AesKey AesKey::random()
{
	AesKey k;
	random_bytes(k.key);
	random_bytes(k.iv);
	return k;
}

CbcStream::CbcStream(const AesKey & k, bool encrypt)
{
	CCCryptorRef ref = nullptr;
	if (CCCryptorCreate(encrypt ? kCCEncrypt : kCCDecrypt, kCCAlgorithmAES, 0, k.key.data(), kCCKeySizeAES256,
	                    k.iv.data(), &ref) != kCCSuccess or
	    not ref)
		throw std::runtime_error("vd: AES init failed");
	ctx = ref;
}

CbcStream::~CbcStream()
{
	if (ctx)
		CCCryptorRelease(static_cast<CCCryptorRef>(ctx));
}

std::vector<uint8_t> CbcStream::update(std::span<const uint8_t> in)
{
	if (in.size() % 16)
		throw std::runtime_error("vd: CBC input not block aligned");
	std::vector<uint8_t> out(in.size() + 16);
	size_t n = 0;
	if (CCCryptorUpdate(static_cast<CCCryptorRef>(ctx), in.data(), in.size(), out.data(), out.size(), &n) != kCCSuccess)
		throw std::runtime_error("vd: AES update failed");
	out.resize(n);
	return out;
}

size_t CbcStream::update(std::span<const uint8_t> in, std::span<uint8_t> out)
{
	if (in.empty())
		return 0;
	if (out.size() < in.size())
		throw std::runtime_error("vd: AES output buffer too small");
	size_t n = 0;
	if (CCCryptorUpdate(static_cast<CCCryptorRef>(ctx), in.data(), in.size(), out.data(), out.size(), &n) != kCCSuccess)
		throw std::runtime_error("vd: AES update failed");
	return n;
}

std::vector<uint8_t> chunk_wrap(const AesKey & k, std::span<const std::vector<uint8_t>> payloads)
{
	CbcStream enc(k, true);
	std::vector<uint8_t> out;
	for (auto & p: payloads)
	{
		std::vector<uint8_t> chunk;
		put_varint(chunk, uint32_t(p.size()));
		chunk.insert(chunk.end(), p.begin(), p.end());
		size_t pad = (16 - chunk.size() % 16) % 16;
		chunk.resize(chunk.size() + pad);
		random_bytes(std::span(chunk).last(pad));
		auto c = enc.update(chunk);
		out.insert(out.end(), c.begin(), c.end());
	}
	return out;
}

std::optional<std::vector<uint8_t>> chunk_unwrap(const AesKey & k, std::span<const uint8_t> in)
{
	if (in.empty() or in.size() % 16)
		return std::nullopt;
	CbcStream dec(k, false);
	auto plain = dec.update(in);
	std::vector<uint8_t> out;
	size_t pos = 0;
	while (pos < plain.size())
	{
		size_t used = 0;
		auto len = get_varint(std::span(plain).subspan(pos), used);
		if (not len or pos + used + *len > plain.size())
			return std::nullopt;
		out.insert(out.end(), plain.begin() + pos + used, plain.begin() + pos + used + *len);
		size_t total = used + *len;
		pos += total + (16 - total % 16) % 16;
	}
	return out;
}

std::string base64(std::span<const uint8_t> b)
{
	std::string out;
	out.reserve(((b.size() + 2) / 3) * 4);
	for (size_t i = 0; i < b.size(); i += 3)
	{
		uint32_t v = uint32_t(b[i]) << 16;
		if (i + 1 < b.size())
			v |= uint32_t(b[i + 1]) << 8;
		if (i + 2 < b.size())
			v |= uint32_t(b[i + 2]);
		out.push_back(kB64[(v >> 18) & 0x3f]);
		out.push_back(kB64[(v >> 12) & 0x3f]);
		out.push_back(i + 1 < b.size() ? kB64[(v >> 6) & 0x3f] : '=');
		out.push_back(i + 2 < b.size() ? kB64[v & 0x3f] : '=');
	}
	return out;
}

std::optional<std::vector<uint8_t>> unbase64(const std::string & s)
{
	if (s.empty() or s.size() % 4)
		return std::nullopt;
	size_t pad = s.ends_with("==") ? 2 : s.ends_with('=') ? 1 : 0;
	for (size_t i = 0; i < s.size() - pad; ++i)
		if (b64_val(static_cast<unsigned char>(s[i])) < 0)
			return std::nullopt;
	std::vector<uint8_t> out;
	out.reserve((s.size() / 4) * 3);
	for (size_t i = 0; i < s.size(); i += 4)
	{
		int a = b64_val(static_cast<unsigned char>(s[i]));
		int b = b64_val(static_cast<unsigned char>(s[i + 1]));
		int c = (s[i + 2] == '=') ? 0 : b64_val(static_cast<unsigned char>(s[i + 2]));
		int d = (s[i + 3] == '=') ? 0 : b64_val(static_cast<unsigned char>(s[i + 3]));
		if (a < 0 or b < 0 or c < 0 or d < 0)
			return std::nullopt;
		uint32_t v = (uint32_t(a) << 18) | (uint32_t(b) << 12) | (uint32_t(c) << 6) | uint32_t(d);
		out.push_back(uint8_t((v >> 16) & 0xff));
		if (s[i + 2] != '=')
			out.push_back(uint8_t((v >> 8) & 0xff));
		if (s[i + 3] != '=')
			out.push_back(uint8_t(v & 0xff));
	}
	return out;
}

std::optional<std::vector<uint8_t>> rsa_encrypt(const std::string & xml, std::span<const uint8_t> data)
{
	auto n = unbase64(xml_element(xml, "Modulus"));
	auto e = unbase64(xml_element(xml, "Exponent"));
	if (not n or n->empty() or not e or e->empty())
		return std::nullopt;

	size_t zi = 0;
	while (zi + 1 < n->size() and (*n)[zi] == 0)
		++zi;
	int key_bits = int((n->size() - zi) * 8);
	auto der = pkcs1_der_from_components(*n, *e);

	CFGuard der_data(CFDataCreate(kCFAllocatorDefault, der.data(), CFIndex(der.size())));
	CFGuard bits_num(CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &key_bits));
	const void * keys[] = {kSecAttrKeyType, kSecAttrKeyClass, kSecAttrKeySizeInBits};
	const void * vals[] = {kSecAttrKeyTypeRSA, kSecAttrKeyClassPublic, bits_num.get()};
	CFGuard attrs(CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 3, &kCFTypeDictionaryKeyCallBacks,
	                                 &kCFTypeDictionaryValueCallBacks));
	if (not der_data or not bits_num or not attrs)
		return std::nullopt;

	CFErrorRef err = nullptr;
	CFGuard key(SecKeyCreateWithData(static_cast<CFDataRef>(der_data.get()),
	                                 static_cast<CFDictionaryRef>(attrs.get()), &err));
	if (err)
		CFRelease(err);
	if (not key)
		return std::nullopt;

	CFGuard pt(CFDataCreate(kCFAllocatorDefault, data.data(), CFIndex(data.size())));
	if (not pt)
		return std::nullopt;
	err = nullptr;
	CFGuard ct(SecKeyCreateEncryptedData(static_cast<SecKeyRef>(const_cast<void *>(key.get())),
	                                     kSecKeyAlgorithmRSAEncryptionOAEPSHA1,
	                                     static_cast<CFDataRef>(pt.get()), &err));
	if (err)
		CFRelease(err);
	if (not ct)
		return std::nullopt;

	auto ct_ref = static_cast<CFDataRef>(ct.get());
	const UInt8 * ptr = CFDataGetBytePtr(ct_ref);
	CFIndex len = CFDataGetLength(ct_ref);
	return std::vector<uint8_t>(ptr, ptr + len);
}

RsaKeyPair::RsaKeyPair(int bits)
{
	CFGuard bits_num(CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &bits));
	const void * keys[] = {kSecAttrKeyType, kSecAttrKeySizeInBits, kSecAttrIsPermanent};
	const void * vals[] = {kSecAttrKeyTypeRSA, bits_num.get(), kCFBooleanFalse};
	CFGuard attrs(CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 3, &kCFTypeDictionaryKeyCallBacks,
	                                 &kCFTypeDictionaryValueCallBacks));
	CFErrorRef err = nullptr;
	SecKeyRef k = SecKeyCreateRandomKey(static_cast<CFDictionaryRef>(attrs.get()), &err);
	if (err)
		CFRelease(err);
	if (not k)
		throw std::runtime_error("vd: SecKeyCreateRandomKey failed");
	pkey = k;
}

RsaKeyPair::~RsaKeyPair()
{
	if (pkey)
		CFRelease(static_cast<SecKeyRef>(pkey));
}

size_t RsaKeyPair::size() const
{
	return SecKeyGetBlockSize(static_cast<SecKeyRef>(pkey));
}

std::string RsaKeyPair::public_xml() const
{
	CFGuard pub(SecKeyCopyPublicKey(static_cast<SecKeyRef>(pkey)));
	if (not pub)
		return "";
	CFErrorRef err = nullptr;
	CFGuard ext(SecKeyCopyExternalRepresentation(static_cast<SecKeyRef>(const_cast<void *>(pub.get())), &err));
	if (err)
		CFRelease(err);
	if (not ext)
		return "";
	auto data_ref = static_cast<CFDataRef>(ext.get());
	std::span<const uint8_t> der(CFDataGetBytePtr(data_ref), size_t(CFDataGetLength(data_ref)));
	std::vector<uint8_t> mod, exp;
	if (not parse_pkcs1_public_der(der, mod, exp))
		return "";
	return "<RSAKeyValue><Modulus>" + base64(mod) + "</Modulus><Exponent>" + base64(exp) + "</Exponent></RSAKeyValue>";
}

std::optional<std::vector<uint8_t>> RsaKeyPair::decrypt(std::span<const uint8_t> in) const
{
	CFGuard ct(CFDataCreate(kCFAllocatorDefault, in.data(), CFIndex(in.size())));
	if (not ct)
		return std::nullopt;
	CFErrorRef err = nullptr;
	CFGuard pt(SecKeyCreateDecryptedData(static_cast<SecKeyRef>(pkey),
	                                     kSecKeyAlgorithmRSAEncryptionOAEPSHA1,
	                                     static_cast<CFDataRef>(ct.get()), &err));
	if (err)
		CFRelease(err);
	if (not pt)
		return std::nullopt;
	auto pt_ref = static_cast<CFDataRef>(pt.get());
	const UInt8 * ptr = CFDataGetBytePtr(pt_ref);
	CFIndex len = CFDataGetLength(pt_ref);
	return std::vector<uint8_t>(ptr, ptr + len);
}
} // namespace obelisk::vd
